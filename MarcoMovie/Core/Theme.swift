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
    static let titleFont = MMDesign.Typography.title
    static let headlineFont = MMDesign.Typography.sectionTitle
    static let bodyFont = MMDesign.Typography.body
    static let captionFont = MMDesign.Typography.caption
    static let cardTitleFont = MMDesign.Typography.cardTitle
    static let cardSubtitleFont = MMDesign.Typography.caption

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
