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

    static let bgCanvas = dynamic(dark: 0x0B0B0C, light: 0xF7F7F5)
    static let bgCard = dynamic(dark: 0x1B1B1D, light: 0xFFFFFF)
    static let bgSheet = dynamic(dark: 0x1B1B1D, light: 0xFFFFFF)
    static let bgSubtle = dynamic(dark: 0x262628, light: 0xEFEFED)
    static let bgPressed = dynamic(dark: 0x2E2E30, light: 0xE8E8E6)
    static let textPrimary = dynamic(dark: 0xF5F5F4, light: 0x141414)
    static let textSecondary = dynamic(dark: 0xC9C9CC, light: 0x55555A)
    static let textTertiary = dynamic(dark: 0x8E8E93, light: 0x9A9AA0)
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

// MARK: - Liquid Glass 材质

/// 统一玻璃材质：iOS 26+ 系统 glassEffect（iOS 27 透明度滑杆自动跟随），
/// 旧系统 ultraThinMaterial + 顶部内高光 + 0.5px 细描边回退。
struct MMGlassModifier: ViewModifier {
    var radius: CGFloat
    var dark: Bool = false

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius))
        } else {
            content
                .background(.ultraThinMaterial)
                .background(
                    LinearGradient(
                        colors: dark
                            ? [.white.opacity(0.14), .white.opacity(0.05), .white.opacity(0.09)]
                            : [.white.opacity(0.55), .white.opacity(0.28), .white.opacity(0.40)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(RoundedRectangle(cornerRadius: radius))
                .overlay(
                    RoundedRectangle(cornerRadius: radius)
                        .stroke(dark ? Color.white.opacity(0.26) : Color.white.opacity(0.8),
                                lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(dark ? 0.35 : 0.10), radius: 18, x: 0, y: 10)
                .shadow(color: .black.opacity(0.04), radius: 4, x: 0, y: 2)
        }
    }
}

extension View {
    /// D4 玻璃浮层（底栏/搜索/pill/圆钮/播放面板统一材质）。
    func mmGlass(radius: CGFloat, dark: Bool = false) -> some View {
        modifier(MMGlassModifier(radius: radius, dark: dark))
    }

    /// 页面底（统一 bgCanvas）。
    func mmPageBackground() -> some View { modifier(MMPageBackground()) }

    /// 实心卡片（bgCard + 大圆角 + 柔影，无描边噪音）。
    func mmCard(radius: CGFloat = MMDesign.Radius.card) -> some View {
        background(MMDesign.bgCard)
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .shadow(color: .black.opacity(0.07), radius: 20, x: 0, y: 10)
            .shadow(color: .black.opacity(0.04), radius: 4, x: 0, y: 2)
    }
}

struct MMPageBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
    }
}

// MARK: - 按压反馈

struct MMPressStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: configuration.isPressed)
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
    }

    private struct ChipGlass: ViewModifier {
        let isSelected: Bool
        func body(content: Content) -> some View {
            if isSelected {
                content.shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 5)
            } else {
                content.mmGlass(radius: 17)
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
