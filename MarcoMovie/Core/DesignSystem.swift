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
    static let bgSubtle = dynamic(dark: 0x262628, light: 0xECE8E1,
                                  darkHighContrast: 0x303033, lightHighContrast: 0xE0DAD0)
    static let bgPressed = dynamic(dark: 0x2E2E30, light: 0xE2DDD4,
                                   darkHighContrast: 0x3A3A3C, lightHighContrast: 0xD5CFC4)
    static let textPrimary = dynamic(dark: 0xF5F5F4, light: 0x141414,
                                     darkHighContrast: 0xFFFFFF, lightHighContrast: 0x000000)
    static let textSecondary = dynamic(dark: 0xC9C9CC, light: 0x55555A,
                                       darkHighContrast: 0xE6E6E9, lightHighContrast: 0x3F3F45)
    static let textTertiary = dynamic(dark: 0x8E8E93, light: 0x76767E,
                                      darkHighContrast: 0xC2C2C8, lightHighContrast: 0x55555A)
    /// 骨架占位专用色：旧 bgSubtle 在暖灰底上对比约 1.10，近乎消失；
    /// 这里只加深骨架本身，不改变普通 subtle 表面与默认页面观感。
    static let skeletonFill = dynamic(dark: 0x2E2E30, light: 0xDDD6CB,
                                      darkHighContrast: 0x48484A, lightHighContrast: 0xCFC6B8)
    /// 卡片描边：深色下阴影几乎不可见，必须靠细描边分层；浅色保持极淡。
    static let cardBorder = Color(uiColor: UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return UIColor.white.withAlphaComponent(highContrast ? 0.34 : 0.12)
        }
        return UIColor.black.withAlphaComponent(highContrast ? 0.28 : 0.045)
    })
    static let hairline = Color(uiColor: UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return UIColor.white.withAlphaComponent(highContrast ? 0.30 : 0.10)
        }
        return UIColor.black.withAlphaComponent(highContrast ? 0.24 : 0.06)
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

    private static func dynamic(dark: UInt32, light: UInt32,
                                darkHighContrast: UInt32? = nil,
                                lightHighContrast: UInt32? = nil) -> Color {
        Color(uiColor: UIColor { trait in
            let highContrast = trait.accessibilityContrast == .high
            if trait.userInterfaceStyle == .dark {
                return UIColor(hex: highContrast ? (darkHighContrast ?? dark) : dark)
            }
            return UIColor(hex: highContrast ? (lightHighContrast ?? light) : light)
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

    /// 跨页面统一的布局 token。默认值刻意保持 D4 现状；大字体只允许
    /// 控件增高/换行，regular width 只限制内容最大宽度，不重构导航。
    enum Layout {
        static let minimumTouchTarget: CGFloat = 44
        static let primaryButtonHeight: CGFloat = 54
        static let rootHeaderMinHeight: CGFloat = 52
        static let pageBottomInset: CGFloat = 120
        static let sheetBottomInset: CGFloat = 32
        static let emptyStateIconDiameter: CGFloat = 72
        static let readableContentMaxWidth: CGFloat = 920
        static let formContentMaxWidth: CGFloat = 760
        static let onboardingContentMaxWidth: CGFloat = 640
        static let emptyStateContentMaxWidth: CGFloat = 560
        static let dockMaxWidth: CGFloat = 560

        /// 视觉尺寸可以小于 44，但有效热区不得小于 44。
        static func touchTargetSize(visual: CGFloat) -> CGFloat {
            max(visual, minimumTouchTarget)
        }

        /// compact 不限制（保持手机全宽）；regular 居中限制，避免 iPad 无限拉宽。
        static func contentMaxWidth(isRegularWidth: Bool,
                                    regularMaxWidth: CGFloat = readableContentMaxWidth) -> CGFloat {
            isRegularWidth ? regularMaxWidth : .infinity
        }

        /// 海报网格列数：手机默认 3 列不变；无障碍大字体降为 2 列保标题可读；
        /// iPad regular 增至 5 列，避免海报被拉得过大。
        static func mediaGridColumnCount(isRegularWidth: Bool,
                                         isAccessibilitySize: Bool) -> Int {
            if isRegularWidth { return isAccessibilitySize ? 4 : 5 }
            return isAccessibilitySize ? 2 : 3
        }

        /// 分段控件在大字体或选项较多时改纵向，避免文字被压扁截断。
        static func shouldStackSegmented(isAccessibilitySize: Bool,
                                         optionCount: Int) -> Bool {
            isAccessibilitySize || optionCount > 3
        }
    }

    // MARK: 字体层级（D4 稿数值，字距收紧）

    enum Typography {
        /// 以 D4 默认字号为基准、相对系统文本样式缩放。默认 Dynamic Type
        /// 下与旧固定字号完全一致；用户调大字体时才等比放大。
        static func scaled(size: CGFloat,
                           weight: Font.Weight = .regular,
                           relativeTo textStyle: Font.TextStyle) -> Font {
            let uiStyle: UIFont.TextStyle
            switch textStyle {
            case .largeTitle: uiStyle = .largeTitle
            case .title: uiStyle = .title1
            case .title2: uiStyle = .title2
            case .title3: uiStyle = .title3
            case .headline: uiStyle = .headline
            case .subheadline: uiStyle = .subheadline
            case .body: uiStyle = .body
            case .callout: uiStyle = .callout
            case .footnote: uiStyle = .footnote
            case .caption: uiStyle = .caption1
            case .caption2: uiStyle = .caption2
            @unknown default: uiStyle = .body
            }
            let scaledSize = UIFontMetrics(forTextStyle: uiStyle).scaledValue(for: size)
            return .system(size: scaledSize, weight: weight)
        }

        static var greeting: Font { scaled(size: 28, weight: .bold, relativeTo: .largeTitle) }
        static var largeTitle: Font { scaled(size: 28, weight: .bold, relativeTo: .largeTitle) }
        static var detailTitle: Font { scaled(size: 38, weight: .bold, relativeTo: .largeTitle) }
        static var title: Font { scaled(size: 20, weight: .bold, relativeTo: .title3) }
        static var sectionTitle: Font { scaled(size: 20, weight: .bold, relativeTo: .title3) }
        static var body: Font { scaled(size: 15, relativeTo: .body) }
        static var cardTitle: Font { scaled(size: 13.5, weight: .semibold, relativeTo: .subheadline) }
        static var caption: Font { scaled(size: 12.5, relativeTo: .caption) }
        static var badge: Font { scaled(size: 10, weight: .semibold, relativeTo: .caption2) }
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
            .font: UIFontMetrics(forTextStyle: .headline).scaledFont(
                for: UIFont.systemFont(ofSize: 17, weight: .semibold)),
        ]
        appearance.largeTitleTextAttributes = [
            .foregroundColor: fg,
            .font: UIFontMetrics(forTextStyle: .largeTitle).scaledFont(
                for: UIFont.systemFont(ofSize: 28, weight: .bold)),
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
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.mmAccessibilityRevision) private var accessibilityRevision
    /// 显式 dark（播放器压视频）或当前深色模式时走深色玻璃。
    private var effectiveDark: Bool { dark || colorScheme == .dark }
    private var increasedContrast: Bool { colorSchemeContrast == .increased }
    /// SwiftUI 对应 environment key 在旧系统不可用，统一读 UIKit 状态；
    /// 设置变更后下一次视图刷新即生效，材质本身不依赖动画。
    private var reduceTransparency: Bool { UIAccessibility.isReduceTransparencyEnabled }

    @ViewBuilder
    func body(content: Content) -> some View {
        let _ = accessibilityRevision
        if reduceTransparency {
            // 减少透明度：完全不用玻璃/材质，改实心暖灰或深灰 + 清晰描边。
            content
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(effectiveDark ? Color(hex: 0x1B1B1D) : MMDesign.bgCard)
                )
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(effectiveDark ? Color.white.opacity(0.34) : Color.black.opacity(0.18),
                                      lineWidth: increasedContrast ? 1 : 0.75)
                )
                .shadow(color: .black.opacity(effectiveDark ? 0.30 : 0.08), radius: 14, x: 0, y: 8)
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay {
                    if increasedContrast {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(effectiveDark ? Color.white.opacity(0.42) : Color.black.opacity(0.24),
                                          lineWidth: 1)
                    }
                }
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
                        .strokeBorder(
                            effectiveDark
                                ? Color.white.opacity(increasedContrast ? 0.42 : 0.26)
                                : Color.black.opacity(increasedContrast ? 0.24 : 0.06),
                            lineWidth: increasedContrast ? 1 : 0.5)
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

    /// 根 Tab 页显式恢复底部 TabBar（与 mmHideTabBar 成对，缺一不可）。
    ///
    /// 2026-12-23 用户真机 bug「点详情再返回，底部导航栏消失」根因：
    /// 全 App 只有二级页声明 `.toolbar(.hidden, for: .tabBar)`，五个
    /// 根页从未声明 `.visible`。SwiftUI 的 toolbar 显隐是偏好传递，
    /// 不是栈状态机：详情页自定义返回键 dismiss()、左边缘手势返回、
    /// 以及短剧 Feed 以 fullScreenCover 打开详情（cover 内详情的
    /// hidden 偏好还会漏到下层 TabView）这三条路径下，pop/收起后
    /// 没有任何一层重新声明 visible，iOS 26 官方 Liquid Glass
    /// TabBar 就停在 hidden 不再回来；iOS 16–25 自绘 dock 同理，
    /// token 只靠详情 onDisappear 移除，一旦漏发（cover 收起/手势
    /// 取消/视图 identity 重建）就永久泄漏、五 Tab 全无底栏。
    ///
    /// 修复口径：每个根页挂本修饰符——声明 `.toolbar(.visible)`，
    /// 且根页每次 onAppear（pop 回根、手势返回完成、切 Tab 落到
    /// 根页、cover/sheet 收起回根页）都清空 dock 隐藏 token 自愈；
    /// 若切回的是仍停在二级页的 Tab，根页不 onAppear、二级页
    /// onAppear 重新 hide，底栏仍正确隐藏，不误恢复。
    func mmShowTabBar() -> some View {
        modifier(MMShowTabBarModifier())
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
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(MMDesign.cardBorder, lineWidth: 0.75)
            )
    }

    /// 保证有效触控热区至少 44×44；视觉元素本身可保持 34/42 等克制尺寸，
    /// 调用方把本修饰符放在 Button label 外层即可。
    func mmMinimumTouchTarget(width: CGFloat = MMDesign.Layout.minimumTouchTarget,
                              height: CGFloat = MMDesign.Layout.minimumTouchTarget) -> some View {
        frame(minWidth: MMDesign.Layout.touchTargetSize(visual: width),
              minHeight: MMDesign.Layout.touchTargetSize(visual: height))
            .contentShape(Rectangle())
    }

    /// iPad regular width 下限制并居中内容；compact 完全保持原布局。
    /// 不应用于 Hero/播放器等应全幅出血的表面。
    func mmReadableContentWidth(
        regularMaxWidth: CGFloat = MMDesign.Layout.readableContentMaxWidth
    ) -> some View {
        modifier(MMReadableContentWidthModifier(regularMaxWidth: regularMaxWidth))
    }

    /// 装饰性图标/分隔线/骨架块不进入 VoiceOver 顺序。
    func mmDecorative() -> some View {
        accessibilityHidden(true)
    }

    /// 分区/页面标题语义，供 VoiceOver 标题导航使用。
    func mmAccessibilityHeader() -> some View {
        accessibilityAddTraits(.isHeader)
    }
}

private struct MMReadableContentWidthModifier: ViewModifier {
    let regularMaxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: MMDesign.Layout.contentMaxWidth(
                isRegularWidth: horizontalSizeClass == .regular,
                regularMaxWidth: regularMaxWidth))
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

/// iOS 16–25 悬浮 dock 显隐协调器（UUID 集合防重复 onAppear 计数漂移）。
@MainActor
final class LegacyDockState: ObservableObject {
    @Published private(set) var hiddenTokens: Set<UUID> = []
    var isHidden: Bool { !hiddenTokens.isEmpty }
    func hide(_ id: UUID) { hiddenTokens.insert(id) }
    func show(_ id: UUID) { hiddenTokens.remove(id) }

    /// 根页出现时自愈：清空全部隐藏 token。
    /// token 的正常移除靠二级页 onDisappear，但 cover 收起、手势
    /// 取消、视图 identity 重建都可能漏发 onDisappear，泄漏的
    /// token 会让 dock 在五 Tab 永久消失（2026-12-23 真机 bug）。
    /// 根页 onAppear 是「用户此刻确实站在根页」的可靠信号，此时
    /// 任何隐藏 token 都已失效；仍停在二级页的 Tab 切回时根页
    /// 不 onAppear、二级页 onAppear 重新 hide，不受影响。
    func restoreAll() {
        guard !hiddenTokens.isEmpty else { return }
        hiddenTokens.removeAll()
    }
}

private struct LegacyDockStateKey: EnvironmentKey {
    static let defaultValue: LegacyDockState? = nil
}

private struct OpenHistoryActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

/// 系统无障碍开关（Reduce Transparency / Reduce Motion / Increase Contrast）
/// 变化时由 RootView 递增。直接读 UIAccessibility 的材质修饰符订阅它，
/// 避免用户在系统设置切换后还要重启 App 才刷新玻璃/微光。
struct MMAccessibilityRevisionKey: EnvironmentKey {
    static let defaultValue: Int = 0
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

    var mmAccessibilityRevision: Int {
        get { self[MMAccessibilityRevisionKey.self] }
        set { self[MMAccessibilityRevisionKey.self] = newValue }
    }
}

private struct MMHideTabBarModifier: ViewModifier {
    @Environment(\.legacyDockState) private var dockState
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .toolbar(.hidden, for: .tabBar)
            // dockState 只在 iOS 16–25 legacy 分支注入，iOS 26 官方
            // TabBar 路径为 nil 自动空操作，不再按版本分支：版本判断
            // 与注入点一旦漂移，hide/show 就可能只执行一半漏 token。
            .onAppear { dockState?.hide(token) }
            .onDisappear { dockState?.show(token) }
    }
}

/// 根页恢复底栏：声明 visible + onAppear 清空 dock token 自愈。
/// 挂载点：首页/搜索（非 embedded）/收藏/我的导航栈根内容
/// （栈内声明，pop 回根即刻切回 visible，二级页 hidden 仍可
/// 覆盖）+ RootView 短剧 Tab 层（Feed 无导航栈根、文件归线 B，
/// cover 详情收起后靠 Feed 重新 onAppear 自愈）。
///
/// 双路径口径（勿改）：legacyDockState 只在 iOS 16–25 legacy
/// 分支注入，该分支系统 TabBar 必须常隐（自绘 dock 替代，见
/// RootView.tabPage），根页若声明 visible 会把系统 TabBar 顶到
/// dock 下面双层底栏；故注入了 dockState 时只做 token 自愈、
/// toolbar 保持 hidden，未注入（iOS 26 官方 Liquid Glass）才
/// 声明 visible。注入点与此判断是同一事实的两面，改一处必改另一处。
private struct MMShowTabBarModifier: ViewModifier {
    @Environment(\.legacyDockState) private var dockState

    func body(content: Content) -> some View {
        content
            .toolbar(dockState == nil ? .visible : .hidden, for: .tabBar)
            .onAppear { dockState?.restoreAll() }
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
    /// Reduce Motion 时只淡入淡出，不做位移动画。
    static var mmDrawer: AnyTransition {
        MMDesign.Motion.reduceMotion
            ? .opacity
            : .move(edge: .trailing).combined(with: .opacity)
    }
    /// 空/加载/内容状态切换：淡入 + 轻微上浮缩放；Reduce Motion 只淡入。
    static var mmStateSwap: AnyTransition {
        MMDesign.Motion.reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 6))
    }
    /// 浮层/toast：自下轻浮现；Reduce Motion 只淡入。
    static var mmFloatUp: AnyTransition {
        MMDesign.Motion.reduceMotion
            ? .opacity
            : .opacity.combined(with: .offset(y: 12))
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
                .font(MMDesign.Typography.scaled(
                    size: 13.5,
                    weight: isSelected ? .semibold : .medium,
                    relativeTo: .subheadline))
                .foregroundColor(isSelected ? MMDesign.onInk : MMDesign.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                // 视觉胶囊仍为 34pt 起步；外层补足 44pt 有效热区，
                // 大字体时胶囊随文字增高而不是截断。
                .frame(minHeight: 34)
                .padding(.horizontal, 15)
                .background(isSelected ? MMDesign.ink : Color.clear)
                .clipShape(Capsule())
                .modifier(ChipGlass(isSelected: isSelected))
                .mmMinimumTouchTarget()
        }
        .buttonStyle(MMPressStyle())
        .mmAnimation(MMDesign.Motion.snappy, value: isSelected)
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "已选中" : "未选中")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private struct ChipGlass: ViewModifier {
        let isSelected: Bool
        @Environment(\.mmAccessibilityRevision) private var accessibilityRevision
        func body(content: Content) -> some View {
            let _ = accessibilityRevision
            if isSelected {
                content.background(
                    Capsule()
                        .fill(MMDesign.ink)
                        .shadow(color: .black.opacity(0.16), radius: 8, x: 0, y: 4)
                )
            } else {
                // 横滑分类栏可能有 15–20 个 chip 并存，使用轻量半透明底 + 0.5pt 细描边替代实时玻璃采样，避免滚动 GPU 过载。
                // 减少透明度时改实心底；描边走动态 hairline，增加对比时自动加深。
                content
                    .background(
                        MMDesign.bgCard.opacity(UIAccessibility.isReduceTransparencyEnabled ? 1 : 0.88),
                        in: Capsule())
                    .overlay(Capsule().strokeBorder(MMDesign.hairline, lineWidth: 0.75))
            }
        }
    }
}

// MARK: - 玻璃圆钮

struct MMGlassCircleButton: View {
    let systemImage: String
    /// 图标按钮必须由调用方给出动作名称，禁止 VoiceOver 只读出符号名。
    let accessibilityLabel: String
    var accessibilityHint: String? = nil
    var dark: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(MMDesign.Typography.scaled(size: 17, weight: .medium, relativeTo: .body))
                .foregroundColor(dark ? .white : MMDesign.textPrimary)
                .frame(width: 42, height: 42)
                .mmGlass(radius: 21, dark: dark)
                .mmDecorative()
                // 视觉圆钮保持 42pt，有效热区补足到 44pt。
                .mmMinimumTouchTarget()
        }
        .buttonStyle(MMPressStyle(scale: 0.92))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint ?? "")
    }
}

// MARK: - 骨架屏

struct MMSkeletonCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shimmer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            RoundedRectangle(cornerRadius: MMDesign.Radius.poster)
                .fill(MMDesign.skeletonFill)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
            RoundedRectangle(cornerRadius: 4)
                .fill(MMDesign.skeletonFill)
                .frame(height: 12)
                .padding(.trailing, 24)
            RoundedRectangle(cornerRadius: 4)
                .fill(MMDesign.skeletonFill)
                .frame(height: 10)
                .padding(.trailing, 56)
        }
        // Reduce Motion 时保持静态可见，不做无限呼吸动画。
        .opacity(reduceMotion ? 0.9 : (shimmer ? 0.55 : 0.95))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                   value: shimmer)
        .onAppear { if !reduceMotion { shimmer = true } }
        .mmDecorative()
    }
}

struct MMSkeletonGrid: View {
    var count: Int = 9
    var voiceOverLabel: String = "正在加载内容"
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let columns = MMDesign.Layout.mediaGridColumnCount(
            isRegularWidth: horizontalSizeClass == .regular,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MMDesign.Space.grid),
                                 count: columns),
                  spacing: 20) {
            ForEach(0..<count, id: \.self) { _ in MMSkeletonCard() }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .mmReadableContentWidth()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(voiceOverLabel)
        .accessibilityAddTraits(.updatesFrequently)
    }
}


/// 五个根 Tab 统一自绘页眉：系统导航栏全部隐藏，避免
/// hidden/large/inline 三种形态切换时高度变化造成抖动。
/// 默认字号下最小高度 52（标题 28pt + 上下留白）；大字体允许增高换行，
/// 不再用固定高度截断。首页 Hero 贴顶是独立需求，本组件不触碰。
struct MMRootHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(MMDesign.Typography.largeTitle)
                .tracking(-0.6)
                .foregroundColor(MMDesign.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .mmAccessibilityHeader()
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.vertical, 6)
        .frame(minHeight: MMDesign.Layout.rootHeaderMinHeight)
        .mmReadableContentWidth()
    }
}

extension MMRootHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}
