import SwiftUI
import UIKit

/// 设计系统 D4 定调：极简黑白灰 + Liquid Glass 毛玻璃。
///
/// 原则（用户 2026-12-18 定调）：
/// - 不用蓝/紫等色系，强调色不存在：选中态/主按钮/进度一律黑白本身；
///   唯一的颜色来自内容层（海报/剧照），状态点仅绿/黄功能色最小面积。
/// - 全部浮层统一一种玻璃材质：iOS 26+ 用系统 glassEffect（随 iOS 27
///   透明度滑杆自动跟随），旧系统 material + 高光描边回退。
/// - 对齐纪律：左右边距统一 20pt，间距 8pt 节奏，控件等高居中。
/// - 浅色：底 #F7F7F5 / 卡白 / 字 #141414；深色：底 #0B0B0C /
///   卡 #1B1B1D / 字 #F5F5F4。跟随系统，不强制深色。
enum MMDesign {

    // MARK: 色板（深/浅动态，纯黑白灰）

    // 浅色对齐 Muse 暖灰：底 #F5F3F0，卡/控件浅暖灰玻璃层，不用纯白。
    static let bgCanvas = dynamic(dark: 0x0B0B0C, light: 0xF5F3F0)
    static let bgCard = dynamic(dark: 0x1B1B1D, light: 0xFBF9F6)
    static let bgSheet = dynamic(dark: 0x1B1B1D, light: 0xFAF8F5)
    static let bgSubtle = dynamic(dark: 0x262628, light: 0xECE8E1)
    static let bgPressed = dynamic(dark: 0x2E2E30, light: 0xE2DDD4)
    static let textPrimary = dynamic(dark: 0xF5F5F4, light: 0x141414)
    static let textSecondary = dynamic(dark: 0xC9C9CC, light: 0x55555A)
    static let textTertiary = dynamic(dark: 0x8E8E93, light: 0x76767E)
    static let hairline = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor.black.withAlphaComponent(0.06)
    })
    /// 墨色：主按钮/选中态填充（浅色黑、深色白）。
    static let ink = dynamic(dark: 0xFFFFFF, light: 0x141414)
    /// 墨色之上的文字。
    static let onInk = dynamic(dark: 0x000000, light: 0xFFFFFF)
    /// 兼容旧调用点：强调色即墨色，不再有彩色强调。
    static var accent: Color { ink }
    static let danger = Color(hex: 0xFF3B30)
    static let success = Color(hex: 0x34C759)
    static let warning = Color(hex: 0xFF9F0A)

    static var pillSelectedFill: Color { ink }
    static var pillUnselectedFill: Color { Color.clear }

    // 兼容设置页旧引用（强调色预设已废弃，仅保留符号避免编译断裂）
    struct AccentPreset: Identifiable {
        let id: Int
        let name: String
        let hex: UInt32
        var color: Color { Color(hex: hex) }
    }
    static let accentPresets: [AccentPreset] = [.init(id: 0, name: "黑白", hex: 0x141414)]
    static let accentDefaultsKey = "mm.accentPreset"

    private static func dynamic(dark: UInt32, light: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            UIColor(hex: trait.userInterfaceStyle == .dark ? dark : light)
        })
    }

    // MARK: 圆角 / 间距（D4 稿数值）

    enum Radius {
        static let card: CGFloat = 26
        static let poster: CGFloat = 16
        static let pill: CGFloat = 999
        static let sheet: CGFloat = 30
        static let dock: CGFloat = 32
        static let episode: CGFloat = 15
        static let thumb: CGFloat = 15
    }

    enum Space {
        static let page: CGFloat = 20
        static let section: CGFloat = 30
        static let grid: CGFloat = 12
        static let row: CGFloat = 12
    }

    // MARK: 字体层级（D4 稿数值，字距收紧）

    enum Typography {
        static let greeting = Font.system(size: 28, weight: .bold)
        static let largeTitle = Font.system(size: 28, weight: .bold)
        static let detailTitle = Font.system(size: 38, weight: .bold)
        static let title = Font.system(size: 20, weight: .bold)
        static let sectionTitle = Font.system(size: 20, weight: .bold)
        static let body = Font.system(size: 15)
        static let cardTitle = Font.system(size: 13.5, weight: .semibold)
        static let caption = Font.system(size: 12.5)
        static let badge = Font.system(size: 10, weight: .semibold)
    }

    /// 导航栏外观：bgCanvas 底 + textPrimary 字（动态色随浅/深自动切换），
    /// 无分隔线。修复此前 AppDelegate 写死黑底白字导致浅色下四 Tab 顶部
    /// 大片黑底、标题错位的问题；RootView onAppear 调用覆盖旧配置。
    static func configureNavigationBar() {
        let bg = UIColor { trait in
            UIColor(hex: trait.userInterfaceStyle == .dark ? 0x0B0B0C : 0xF5F3F0)
        }
        let fg = UIColor { trait in
            UIColor(hex: trait.userInterfaceStyle == .dark ? 0xF5F5F4 : 0x141414)
        }
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = bg
        appearance.shadowColor = .clear
        appearance.titleTextAttributes = [
            .foregroundColor: fg,
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
        ]
        appearance.largeTitleTextAttributes = [
            .foregroundColor: fg,
            .font: UIFont.systemFont(ofSize: 28, weight: .bold),
        ]
        // 返回按钮/工具栏图标跟随墨色（浅黑深白）。
        UINavigationBar.appearance().tintColor = UIColor { trait in
            UIColor(hex: trait.userInterfaceStyle == .dark ? 0xFFFFFF : 0x141414)
        }
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        UINavigationBar.appearance().compactScrollEdgeAppearance = appearance
    }

    /// 柔和双层阴影（大范围低透明 + 近距小影），浅色用、深色弱化。
    static func softShadow(_ view: some View) -> some View {
        view
            .shadow(color: .black.opacity(0.07), radius: 20, x: 0, y: 10)
            .shadow(color: .black.opacity(0.04), radius: 4, x: 0, y: 2)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - 外观模式（跟随系统 / 浅色 / 深色）

enum MMAppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
    /// nil = 跟随系统。
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - Liquid Glass 材质

/// 统一玻璃材质：iOS 26+ 系统 glassEffect（iOS 27 透明度滑杆自动跟随），
/// 旧系统 ultraThinMaterial + 顶部内高光 + 0.5px 细描边回退。
struct MMGlassModifier: ViewModifier {
    var radius: CGFloat
    var dark: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    /// 显式 dark（播放器压视频）或当前深色模式时走深色玻璃。
    private var effectiveDark: Bool { dark || colorScheme == .dark }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content
                .background(.ultraThinMaterial)
                .background(
                    LinearGradient(
                        colors: effectiveDark
                            ? [.white.opacity(0.14), .white.opacity(0.05), .white.opacity(0.09)]
                            : [Color(hex: 0xFBF9F6).opacity(0.72), Color(hex: 0xF1EDE6).opacity(0.55), Color(hex: 0xFAF8F5).opacity(0.62)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .stroke(effectiveDark ? Color.white.opacity(0.26) : Color.black.opacity(0.06),
                                lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(effectiveDark ? 0.35 : 0.10), radius: 18, x: 0, y: 10)
                .shadow(color: .black.opacity(0.04), radius: 4, x: 0, y: 2)
        }
    }
}

extension View {
    /// D4 玻璃浮层（底栏/搜索/pill/圆钮/播放面板统一材质）。
    func mmGlass(radius: CGFloat, dark: Bool = false) -> some View {
        modifier(MMGlassModifier(radius: radius, dark: dark))
    }

    /// 导航栏底与页面底同色（bgCanvas），浅/深自动，消除黑底断层；
    /// 状态栏字色随模式，大标题显式 large 防 List/ScrollView 页标题消失。
    func mmNavigationBar() -> some View {
        modifier(MMNavigationBarModifier())
    }

    /// 二级 Push 页面隐藏底部 TabBar：iOS 26+ 走系统 `.toolbar(.hidden, for: .tabBar)`，
    /// iOS 16–25 联动 RootView 自绘悬浮 dock（以 UUID 集合幂等计数，支持多层 push/pop）。
    func mmHideTabBar() -> some View {
        modifier(MMHideTabBarModifier())
    }

    /// 隐藏导航栏的全屏/深色头图页 UIKit 桥接：
    /// - `lightStatusBar`: 浅色 App 模式下让深色海报/详情页顶部状态栏保持白字可读；
    /// - `enableInteractivePop`: 隐藏导航栏后恢复系统左边缘右滑返回手势。
    func mmNavigationChrome(lightStatusBar: Bool = false,
                            enableInteractivePop: Bool = false) -> some View {
        background(
            MMNavigationChromeBridge(lightStatusBar: lightStatusBar,
                                     enableInteractivePop: enableInteractivePop)
                .frame(width: 0, height: 0)
        )
        .toolbarColorScheme(lightStatusBar ? .dark : nil, for: .navigationBar)
    }

    /// 将用户选择的浅色/深色/跟随系统同步到 UIWindow.overrideUserInterfaceStyle，
    /// 避免外层 `.preferredColorScheme` 覆盖子页面（如纯黑详情页）的状态栏字色。
    func mmWindowAppearance(_ modeRaw: String) -> some View {
        background(MMWindowAppearanceBridge(modeRaw: modeRaw).frame(width: 0, height: 0))
    }

    /// 页面底（统一 bgCanvas）。
    func mmPageBackground() -> some View { modifier(MMPageBackground()) }

    /// 实心卡片：先裁内容圆角，再把单层阴影挂在底层纯色 RoundedRectangle 上，
    /// CoreAnimation 直接走解析式 shadowPath 快路，零整卡离屏光栅化。
    func mmCard(radius: CGFloat = MMDesign.Radius.card) -> some View {
        clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(MMDesign.bgCard)
                    .shadow(color: .black.opacity(0.07), radius: 12, x: 0, y: 6)
            )
    }
}

/// iOS 16–25 悬浮 dock 显隐协调器（UUID 集合防重复 onAppear 计数漂移）。
@MainActor
final class LegacyDockState: ObservableObject {
    @Published private(set) var hiddenTokens: Set<UUID> = []
    var isHidden: Bool { !hiddenTokens.isEmpty }
    func hide(_ id: UUID) { hiddenTokens.insert(id) }
    func show(_ id: UUID) { hiddenTokens.remove(id) }
}

private struct LegacyDockStateKey: EnvironmentKey {
    static let defaultValue: LegacyDockState? = nil
}

private struct OpenHistoryActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var legacyDockState: LegacyDockState? {
        get { self[LegacyDockStateKey.self] }
        set { self[LegacyDockStateKey.self] = newValue }
    }

    var mmOpenHistory: (() -> Void)? {
        get { self[OpenHistoryActionKey.self] }
        set { self[OpenHistoryActionKey.self] = newValue }
    }
}

private struct MMHideTabBarModifier: ViewModifier {
    @Environment(\.legacyDockState) private var dockState
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .toolbar(.hidden, for: .tabBar)
            .onAppear {
                if #unavailable(iOS 26.0) {
                    dockState?.hide(token)
                }
            }
            .onDisappear {
                if #unavailable(iOS 26.0) {
                    dockState?.show(token)
                }
            }
    }
}

private struct MMNavigationChromeBridge: UIViewControllerRepresentable {
    let lightStatusBar: Bool
    let enableInteractivePop: Bool

    final class Controller: UIViewController {
        var lightStatusBar = false
        var enableInteractivePop = false
        private weak var trackedNav: UINavigationController?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if lightStatusBar, let nav = trackedNav ?? navigationController {
                nav.navigationBar.barStyle = .default
                nav.setNeedsStatusBarAppearanceUpdate()
            }
        }

        func apply() {
            guard let nav = navigationController else { return }
            trackedNav = nav
            if enableInteractivePop {
                nav.interactivePopGestureRecognizer?.isEnabled = true
                nav.interactivePopGestureRecognizer?.delegate = nil
            }
            let targetStyle: UIBarStyle = lightStatusBar ? .black : .default
            if nav.navigationBar.barStyle != targetStyle {
                nav.navigationBar.barStyle = targetStyle
                nav.setNeedsStatusBarAppearanceUpdate()
            }
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let vc = Controller()
        vc.lightStatusBar = lightStatusBar
        vc.enableInteractivePop = enableInteractivePop
        return vc
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        guard uiViewController.lightStatusBar != lightStatusBar
                || uiViewController.enableInteractivePop != enableInteractivePop else {
            return
        }
        uiViewController.lightStatusBar = lightStatusBar
        uiViewController.enableInteractivePop = enableInteractivePop
        uiViewController.apply()
    }
}

private struct MMWindowAppearanceBridge: UIViewRepresentable {
    let modeRaw: String

    func makeUIView(context: Context) -> AppearanceProbeView {
        let view = AppearanceProbeView()
        view.modeRaw = modeRaw
        return view
    }

    func updateUIView(_ view: AppearanceProbeView, context: Context) {
        guard view.modeRaw != modeRaw else { return }
        view.modeRaw = modeRaw
        view.apply()
    }

    final class AppearanceProbeView: UIView {
        var modeRaw: String = "system"

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            let style: UIUserInterfaceStyle
            switch MMAppearanceMode(rawValue: modeRaw) ?? .system {
            case .system: style = .unspecified
            case .light: style = .light
            case .dark: style = .dark
            }
            window?.overrideUserInterfaceStyle = style
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for win in scene.windows where win.overrideUserInterfaceStyle != style {
                    win.overrideUserInterfaceStyle = style
                }
            }
        }
    }
}

struct MMNavigationBarModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(MMDesign.bgCanvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(colorScheme == .dark ? .dark : .light, for: .navigationBar)
    }
}

struct MMPageBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
    }
}

// MARK: - 动效（统一 spring 约 0.35s，尊重 Reduce Motion）

extension MMDesign {
    enum Motion {
        /// 全局统一弹性曲线：Tab/指示块/抽屉/淡入共用。
        static let spring = Animation.spring(response: 0.38, dampingFraction: 0.82)
        static let snappy = Animation.spring(response: 0.30, dampingFraction: 0.85)
        /// 右侧抽屉滑入/滑出：稍长行程、落点不弹过头。
        static let drawer = Animation.spring(response: 0.44, dampingFraction: 0.86)
        /// 全屏进/退方向旋转：与系统几何旋转同节奏的布局过渡。
        static let rotation = Animation.spring(response: 0.52, dampingFraction: 0.88)
        static let fade = Animation.easeInOut(duration: 0.28)

        /// Reduce Motion 时一律降级为短淡入淡出（UIKit 侧同判）。
        static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
        static func resolved(_ animation: Animation) -> Animation {
            reduceMotion ? .easeInOut(duration: 0.18) : animation
        }
    }
}

/// 统一动画入口：自动尊重 Reduce Motion，避免各处裸 withAnimation 漏判。
func withMMAnimation(_ animation: Animation = MMDesign.Motion.spring,
                     _ body: () -> Void) {
    withAnimation(MMDesign.Motion.resolved(animation), body)
}

extension AnyTransition {
    /// 右侧抽屉：从右滑入/向右滑出 + 淡入（选集/设置面板共用）。
    static var mmDrawer: AnyTransition {
        .move(edge: .trailing).combined(with: .opacity)
    }
    /// 空/加载/内容状态切换：淡入 + 轻微上浮缩放。
    static var mmStateSwap: AnyTransition {
        .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 6))
    }
    /// 浮层/toast：自下轻浮现。
    static var mmFloatUp: AnyTransition {
        .opacity.combined(with: .offset(y: 12))
    }
}

extension View {
    /// 值变化动画（统一曲线 + Reduce Motion 降级）。
    func mmAnimation<V: Equatable>(_ animation: Animation = MMDesign.Motion.spring,
                                   value: V) -> some View {
        self.animation(MMDesign.Motion.resolved(animation), value: value)
    }
}

/// 详情页共享元素感转场：iOS 18+ 海报 zoom，旧系统默认 push。
struct MMZoomTransition: ViewModifier {
    let id: String
    let namespace: Namespace.ID
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            content
        }
    }
}

extension View {
    func mmZoomTransition(id: String, namespace: Namespace.ID) -> some View {
        modifier(MMZoomTransition(id: id, namespace: namespace))
    }
    /// 海报转场源标记（iOS 18+），旧系统无操作。
    @ViewBuilder
    func mmZoomSource(id: String, namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
    }
}

// MARK: - 按压反馈

struct MMPressStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? scale : 1))
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : MMDesign.Motion.snappy,
                       value: configuration.isPressed)
    }
}

// MARK: - 分类 pill（选中墨底白字，未选玻璃）

struct MMChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                .foregroundColor(isSelected ? MMDesign.onInk : MMDesign.textSecondary)
                .frame(height: 34)
                .padding(.horizontal, 15)
                .background(isSelected ? MMDesign.ink : Color.clear)
                .clipShape(Capsule())
                .modifier(ChipGlass(isSelected: isSelected))
        }
        .buttonStyle(MMPressStyle())
        .mmAnimation(MMDesign.Motion.snappy, value: isSelected)
    }

    private struct ChipGlass: ViewModifier {
        let isSelected: Bool
        func body(content: Content) -> some View {
            if isSelected {
                content.background(
                    Capsule()
                        .fill(MMDesign.ink)
                        .shadow(color: .black.opacity(0.16), radius: 8, x: 0, y: 4)
                )
            } else {
                // 横滑分类栏可能有 15–20 个 chip 并存，使用轻量半透明底 + 0.5pt 细描边替代实时玻璃采样，避免滚动 GPU 过载。
                content
                    .background(MMDesign.bgCard.opacity(0.88), in: Capsule())
                    .overlay(Capsule().stroke(MMDesign.hairline, lineWidth: 0.5))
            }
        }
    }
}

// MARK: - 玻璃圆钮

struct MMGlassCircleButton: View {
    let systemImage: String
    var dark: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(dark ? .white : MMDesign.textPrimary)
                .frame(width: 42, height: 42)
                .mmGlass(radius: 21, dark: dark)
        }
        .buttonStyle(MMPressStyle(scale: 0.92))
    }
}

// MARK: - 骨架屏

struct MMSkeletonCard: View {
    @State private var shimmer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            RoundedRectangle(cornerRadius: MMDesign.Radius.poster)
                .fill(MMDesign.bgSubtle)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
            RoundedRectangle(cornerRadius: 4)
                .fill(MMDesign.bgSubtle)
                .frame(height: 12)
                .padding(.trailing, 24)
            RoundedRectangle(cornerRadius: 4)
                .fill(MMDesign.bgSubtle)
                .frame(height: 10)
                .padding(.trailing, 56)
        }
        .opacity(shimmer ? 0.45 : 0.9)
        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: shimmer)
        .onAppear { shimmer = true }
    }
}

struct MMSkeletonGrid: View {
    var count: Int = 9
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MMDesign.Space.grid),
                                 count: 3),
                  spacing: 20) {
            ForEach(0..<count, id: \.self) { _ in MMSkeletonCard() }
        }
        .padding(.horizontal, MMDesign.Space.page)
    }
}


/// 五个根 Tab 统一自绘页眉：系统导航栏全部隐藏，避免
/// hidden/large/inline 三种形态切换时高度变化造成抖动。
/// 页眉高度恒定 52（标题 28pt + 上下留白），五页完全一致。
struct MMRootHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(MMDesign.Typography.largeTitle)
                .tracking(-0.6)
                .foregroundColor(MMDesign.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, MMDesign.Space.page)
        .frame(height: 52)
    }
}

extension MMRootHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}
