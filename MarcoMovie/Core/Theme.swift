import SwiftUI

/// 全局主题：映射到 MMDesign（D4 极简黑白灰 + Liquid Glass）。
/// 保留旧 API 名，各页面无需改调用点即可换装。
enum Theme {
    // MARK: 颜色
    static var accent: Color { MMDesign.accent }
    static let background = MMDesign.bgCanvas
    static let secondaryBackground = MMDesign.bgSubtle
    static let cardBackground = MMDesign.bgCard
    static let placeholderBackground = MMDesign.bgSubtle
    static let primaryText = MMDesign.textPrimary
    static let secondaryText = MMDesign.textSecondary
    static let tertiaryText = MMDesign.textTertiary
    static let separator = MMDesign.hairline

    // MARK: 字体
    static var titleFont: Font { MMDesign.Typography.title }
    static var headlineFont: Font { MMDesign.Typography.sectionTitle }
    static var bodyFont: Font { MMDesign.Typography.body }
    static var captionFont: Font { MMDesign.Typography.caption }
    static var cardTitleFont: Font { MMDesign.Typography.cardTitle }
    static var cardSubtitleFont: Font { MMDesign.Typography.caption }

    // MARK: 间距
    static let spacingXS: CGFloat = 4
    static let spacingS: CGFloat = 8
    static let spacingM: CGFloat = 12
    static let spacingL: CGFloat = 20
    static let spacingXL: CGFloat = 24

    // MARK: 圆角与海报比例
    static let cornerRadius: CGFloat = MMDesign.Radius.poster
    static let posterAspectRatio: CGFloat = 2.0 / 3.0 // 宽 / 高
}
