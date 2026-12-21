import SwiftUI

// MARK: - 自绘表单体系（弃用 Form/List）
//
// 为什么不用系统 Form/List：iOS 26/27 下 Section header/footer 由系统
// supplementary view 承载，listRowBackground 只作用于行，header/footer
// 保持系统纯白（浅色）/纯黑（深色）方块，与暖灰卡片割裂，且行高、
// 分组间距、圆角全不可控（真机截图实证）。用户面页面统一自绘：
// 页边距 20、卡片圆角 26、行高 54、图标槽 28、分隔线内缩 16。

/// 表单页容器：ScrollView + 统一间距与底部 Tab 净空。
struct MMFormPage<Content: View>: View {
    var bottomInset: CGFloat = 120
    @ViewBuilder var content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                content()
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, 12)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .mmPageBackground()
    }
}

/// 表单分区：小字标题（13 semibold 次级色）+ 卡片 + 脚注（12.5 次级色）。
struct MMFormSection<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    /// false 时内容直接放（自带轨道的分段控件避免卡中卡）。
    var card: Bool = true
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(MMDesign.textSecondary)
                    .padding(.leading, 4)
            }
            if card {
                VStack(spacing: 0) { content() }
                    .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous)
                            .fill(MMDesign.bgCard)
                            .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 5)
                    )
            } else {
                content()
            }
            if let footer {
                Text(footer)
                    .font(.system(size: 12.5))
                    .foregroundColor(MMDesign.textSecondary)
                    .lineSpacing(3)
                    .padding(.leading, 4)
                    .padding(.trailing, 8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 卡片内分隔线：左右内缩 16，与行内容对齐。
struct MMFormDivider: View {
    /// 图标行传 56（16 边距+28 图标槽+12 间距），纯文本行 16。
    var inset: CGFloat = 16
    var body: some View {
        Rectangle()
            .fill(MMDesign.hairline)
            .frame(height: 0.5)
            .padding(.leading, inset)
    }
}

/// 行按压：背景高亮不缩放，避免圆角卡内露底/与分隔线错位。
struct MMRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? MMDesign.bgPressed : Color.clear)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    /// 表单行统一规格：最小高 54、左右内边距 16、字号 15。
    func mmFormRow() -> some View {
        self
            .font(.system(size: 15))
            .foregroundColor(MMDesign.textPrimary)
            .frame(minHeight: 54)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// 导航行：图标槽 28（图标 19pt）+ 标题 + 右侧值 + chevron。
struct MMNavRow<Destination: View>: View {
    let title: String
    var systemImage: String? = nil
    var value: String? = nil
    @ViewBuilder var destination: () -> Destination

    var body: some View {
        NavigationLink { destination() } label: {
            HStack(spacing: 12) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 19, weight: .regular))
                        .frame(width: 28, alignment: .center)
                }
                Text(title)
                Spacer(minLength: 12)
                if let value {
                    Text(value)
                        .font(.system(size: 14))
                        .foregroundColor(MMDesign.textTertiary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(MMDesign.textTertiary.opacity(0.7))
            }
            .mmFormRow()
        }
        .buttonStyle(MMRowPressStyle())
    }
}

/// 动作行（按钮）：图标槽与导航行一致，危险操作走 danger 色。
struct MMActionRow: View {
    let title: String
    var systemImage: String? = nil
    var destructive: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 19, weight: .regular))
                        .frame(width: 28, alignment: .center)
                }
                Text(title)
                Spacer(minLength: 0)
            }
            .foregroundColor(destructive ? MMDesign.danger : MMDesign.textPrimary)
            .mmFormRow()
            .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(MMRowPressStyle())
        .disabled(disabled)
    }
}

/// 开关行。
struct MMToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .tint(MMDesign.success)
                .accessibilityLabel(title)
        }
        .mmFormRow()
    }
}

/// 文本输入行：占位即标签，行高与其它行一致。
struct MMTextFieldRow: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textInputAutocapitalization(.never)
        .disableAutocorrection(true)
        .keyboardType(keyboard)
        .onSubmit { onSubmit?() }
        .mmFormRow()
    }
}

/// 自绘分段控件：暖灰轨道 + 浅色选中块（深色反之），选中态明确可见。
/// 系统 segmented 在深色下选中块与轨道同色、看不出选中（截图实证）。
struct MMSegmented<T: Hashable>: View {
    let options: [(value: T, title: String)]
    @Binding var selection: T
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var indicator

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button {
                    withMMAnimation(MMDesign.Motion.snappy) { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .foregroundColor(selected ? MMDesign.textPrimary : MMDesign.textSecondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(selectedFill)
                                    .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
                                    .matchedGeometryEffect(id: "segment", in: indicator)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle(scale: 0.97))
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(4)
        .background(MMDesign.bgSubtle)
        .clipShape(Capsule())
    }

    private var selectedFill: Color {
        colorScheme == .dark ? Color(hex: 0x3A3A3C) : MMDesign.bgSheet
    }
}

/// 信息型分区（调试/说明类）：卡片内边距 16、行距 12，内容左对齐。
/// 与 MMFormSection 的区别：行不自带内边距时用这个，避免贴边。
struct MMInfoSection<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    /// false 时内容直接放（自带轨道的分段控件避免卡中卡）。
    var card: Bool = true
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(MMDesign.textSecondary)
                    .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 12) { content() }
                .font(.system(size: 15))
                .foregroundColor(MMDesign.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(MMDesign.bgCard)
                .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card))
                .shadow(color: .black.opacity(0.05), radius: 16, x: 0, y: 8)
            if let footer {
                Text(footer)
                    .font(.system(size: 12.5))
                    .foregroundColor(MMDesign.textSecondary)
                    .lineSpacing(3)
                    .padding(.leading, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
