import SwiftUI

/// 全局主题常量：颜色 / 字体 / 间距 / 圆角。
/// 颜色尽量用系统语义色，自动适配深浅色；品牌色固定。
enum Theme {
    // MARK: 颜色
    static let accent = Color(red: 0.91, green: 0.30, blue: 0.24) // 品牌红
    static let background = Color(.systemBackground)
    static let secondaryBackground = Color(.secondarySystemBackground)
    static let cardBackground = Color(.secondarySystemBackground)
    static let placeholderBackground = Color(.tertiarySystemFill)
    static let primaryText = Color(.label)
    static let secondaryText = Color(.secondaryLabel)
    static let separator = Color(.separator)

    // MARK: 字体
    static let titleFont = Font.title2.weight(.bold)
    static let headlineFont = Font.headline
    static let bodyFont = Font.body
    static let captionFont = Font.caption
    static let cardTitleFont = Font.subheadline.weight(.medium)
    static let cardSubtitleFont = Font.caption

    // MARK: 间距
    static let spacingXS: CGFloat = 4
    static let spacingS: CGFloat = 8
    static let spacingM: CGFloat = 12
    static let spacingL: CGFloat = 16
    static let spacingXL: CGFloat = 24

    // MARK: 圆角与海报比例
    static let cornerRadius: CGFloat = 10
    static let posterAspectRatio: CGFloat = 2.0 / 3.0 // 宽 / 高
}
