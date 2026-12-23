import SwiftUI

// MARK: - 自绘表单体系（弃用 Form/List）
//
// 为什么不用系统 Form/List：iOS 26/27 下 Section header/footer 由系统
// supplementary view 承载，listRowBackground 只作用于行，header/footer
// 保持系统纯白（浅色）/纯黑（深色）方块，与暖灰卡片割裂，且行高、
// 分组间距、圆角全不可控（真机截图实证）。用户面页面统一自绘：
// 页边距 20、卡片圆角 26、行高 54、图标槽 28、分隔线内缩 16。
//
// 无障碍口径：默认 Dynamic Type 下保持上述 D4 尺寸；大字体时字号、
// 间距和行高一起增长并允许换行。所有可点行至少 54pt 高，分段选项
// 视觉胶囊可保持 36pt，但有效热区补足到 44pt。

/// 表单页容器：ScrollView + 统一间距与底部 Tab 净空。
/// regular width（iPad）限制表单最大宽度并居中，compact 保持全宽。
struct MMFormPage<Content: View>: View {
    var bottomInset: CGFloat = MMDesign.Layout.pageBottomInset
    @ViewBuilder var content: () -> Content
    @ScaledMetric(relativeTo: .body) private var sectionSpacing: CGFloat = 28
    @ScaledMetric(relativeTo: .body) private var topPadding: CGFloat = 12

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: sectionSpacing) {
                content()
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, topPadding)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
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
    @ScaledMetric(relativeTo: .body) private var stackSpacing: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: stackSpacing) {
            if let title {
                Text(title)
                    .font(MMDesign.Typography.scaled(size: 13, weight: .semibold, relativeTo: .footnote))
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)
                    .mmAccessibilityHeader()
            }
            if card {
                VStack(spacing: 0) { content() }
                    .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous)
                            .fill(MMDesign.bgCard)
                            .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 5)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous)
                            .strokeBorder(MMDesign.cardBorder, lineWidth: 0.75)
                    )
            } else {
                content()
            }
            if let footer {
                Text(footer)
                    .font(MMDesign.Typography.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineSpacing(3)
                    .padding(.leading, 4)
                    .padding(.trailing, 8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 卡片内分隔线：左右内缩 16，与行内容对齐。纯装饰，不进 VoiceOver。
struct MMFormDivider: View {
    /// 图标行传 56（16 边距+28 图标槽+12 间距），纯文本行 16。
    var inset: CGFloat = 16
    var body: some View {
        Rectangle()
            .fill(MMDesign.hairline)
            .frame(height: 0.75)
            .padding(.leading, inset)
            .mmDecorative()
    }
}

/// 行按压：背景高亮不缩放，避免圆角卡内露底/与分隔线错位。
struct MMRowPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? MMDesign.bgPressed : Color.clear)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12),
                       value: configuration.isPressed)
    }
}

private struct MMFormRowModifier: ViewModifier {
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 54
    @ScaledMetric(relativeTo: .body) private var horizontalPadding: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var verticalPadding: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .font(MMDesign.Typography.body)
            .foregroundColor(MMDesign.textPrimary)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(minHeight: max(MMDesign.Layout.minimumTouchTarget, minHeight))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

extension View {
    /// 表单行统一规格：默认最小高 54、左右内边距 16、字号 15；
    /// 大字体时三者随 Dynamic Type 增长，关键文字换行不截断。
    func mmFormRow() -> some View {
        modifier(MMFormRowModifier())
    }
}

/// 导航行：图标槽 28（图标 19pt）+ 标题 + 右侧值 + chevron。
/// 图标与 chevron 为装饰；VoiceOver 读标题、当前值和打开提示。
struct MMNavRow<Destination: View>: View {
    let title: String
    var systemImage: String? = nil
    var value: String? = nil
    var accessibilityHint: String? = nil
    @ViewBuilder var destination: () -> Destination
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationLink { destination() } label: {
            HStack(spacing: 12) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(MMDesign.Typography.scaled(size: 19, relativeTo: .body))
                        .frame(width: 28, alignment: .center)
                        .mmDecorative()
                }
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 12)
                if let value {
                    Text(value)
                        .font(MMDesign.Typography.scaled(size: 14, relativeTo: .subheadline))
                        .foregroundColor(MMDesign.textTertiary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Image(systemName: "chevron.right")
                    .font(MMDesign.Typography.scaled(size: 13, weight: .semibold, relativeTo: .footnote))
                    .foregroundColor(MMDesign.textTertiary.opacity(0.7))
                    .mmDecorative()
            }
            .mmFormRow()
        }
        .buttonStyle(MMRowPressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "")
        .accessibilityHint(accessibilityHint ?? "打开")
    }
}

/// 动作行（按钮）：图标槽与导航行一致，危险操作走 danger 色。
struct MMActionRow: View {
    let title: String
    var systemImage: String? = nil
    var destructive: Bool = false
    var disabled: Bool = false
    var accessibilityHint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(MMDesign.Typography.scaled(size: 19, relativeTo: .body))
                        .frame(width: 28, alignment: .center)
                        .mmDecorative()
                }
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundColor(destructive ? MMDesign.danger : MMDesign.textPrimary)
            .mmFormRow()
            .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(MMRowPressStyle())
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityHint(accessibilityHint ?? (destructive ? "危险操作" : ""))
        .accessibilityValue(disabled ? "不可用" : "")
    }
}

/// 开关行。标题可换行；开关本身提供开/关值，整行高度至少 54pt。
struct MMToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var accessibilityHint: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            Spacer(minLength: 12)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .tint(MMDesign.success)
                .frame(minWidth: MMDesign.Layout.minimumTouchTarget,
                       minHeight: MMDesign.Layout.minimumTouchTarget)
                .accessibilityLabel(title)
                .accessibilityValue(isOn ? "开" : "关")
                .accessibilityHint(accessibilityHint ?? "轻点两下切换")
        }
        .mmFormRow()
    }
}

/// 文本输入行：占位同时作为 VoiceOver 标签，避免 placeholder 即标签
/// 在已填写后失去语义。安全字段不朗读真实内容，只报是否已填写。
struct MMTextFieldRow: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var accessibilityHint: String? = nil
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
        .accessibilityLabel(placeholder)
        .accessibilityValue(secure ? (text.isEmpty ? "未填写" : "已填写") : text)
        .accessibilityHint(accessibilityHint ?? (secure ? "安全文本输入" : "文本输入"))
    }
}

/// 带可见标签的输入行：不再只靠 placeholder 说明用途；大字体时标签和
/// 输入框纵向增高。安全字段不朗读真实内容，只报是否已填写。
struct MMLabeledFieldRow: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var multiline: Bool = false
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(MMDesign.Typography.scaled(size: 15, weight: .semibold, relativeTo: .subheadline))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .mmAccessibilityHeader()
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else if multiline {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .lineLimit(1...3)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(MMDesign.Typography.body)
            .foregroundColor(MMDesign.textPrimary)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .keyboardType(keyboard)
            .frame(minHeight: MMDesign.Layout.minimumTouchTarget)
            .onSubmit { onSubmit?() }
            .accessibilityLabel(label)
            .accessibilityValue(secure ? (text.isEmpty ? "未填写" : "已填写") : text)
            .accessibilityHint(secure ? "安全文本输入" : "文本输入")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 自绘分段控件：暖灰轨道 + 浅色选中块（深色反之），选中态明确可见。
/// 系统 segmented 在深色下选中块与轨道同色、看不出选中（截图实证）。
/// 默认总高仍 44；每个选项有效热区 44，选中胶囊视觉高 36。
/// 无障碍大字体或选项超过 3 个时改纵向排列，避免文字截断。
struct MMSegmented<T: Hashable>: View {
    let options: [(value: T, title: String)]
    @Binding var selection: T
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var selectedHeight: CGFloat = 36
    @Namespace private var indicator

    private var shouldStack: Bool {
        MMDesign.Layout.shouldStackSegmented(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            optionCount: options.count)
    }

    var body: some View {
        Group {
            if shouldStack {
                VStack(spacing: 4) {
                    ForEach(options, id: \.value) { option in
                        segmentButton(option)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    ForEach(options, id: \.value) { option in
                        segmentButton(option)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, shouldStack ? 4 : 0)
        .background(MMDesign.bgSubtle)
        .clipShape(RoundedRectangle(cornerRadius: shouldStack ? 22 : 999, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: shouldStack ? 22 : 999, style: .continuous)
                .strokeBorder(MMDesign.cardBorder, lineWidth: 0.75)
        )
    }

    private func segmentButton(_ option: (value: T, title: String)) -> some View {
        let selected = option.value == selection
        return Button {
            withMMAnimation(MMDesign.Motion.snappy) { selection = option.value }
        } label: {
            Text(option.title)
                .font(MMDesign.Typography.scaled(
                    size: 14,
                    weight: selected ? .semibold : .medium,
                    relativeTo: .subheadline))
                .foregroundColor(selected ? MMDesign.textPrimary : MMDesign.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .frame(minHeight: MMDesign.Layout.minimumTouchTarget)
                .background {
                    if selected {
                        Capsule()
                            .fill(selectedFill)
                            .frame(height: min(68, max(36, selectedHeight)))
                            .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
                            .matchedGeometryEffect(id: "segment", in: indicator)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle(scale: 0.97))
        .accessibilityLabel(option.title)
        .accessibilityValue(selected ? "已选中" : "未选中")
        .accessibilityHint(selected ? "" : "轻点两下选择")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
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
    @ScaledMetric(relativeTo: .body) private var stackSpacing: CGFloat = 8
    @ScaledMetric(relativeTo: .body) private var contentSpacing: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var contentPadding: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: stackSpacing) {
            if let title {
                Text(title)
                    .font(MMDesign.Typography.scaled(size: 13, weight: .semibold, relativeTo: .footnote))
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)
                    .mmAccessibilityHeader()
            }
            Group {
                if card {
                    VStack(alignment: .leading, spacing: contentSpacing) { content() }
                        .font(MMDesign.Typography.body)
                        .foregroundColor(MMDesign.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(contentPadding)
                        .background(MMDesign.bgCard)
                        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous)
                                .strokeBorder(MMDesign.cardBorder, lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.05), radius: 16, x: 0, y: 8)
                } else {
                    VStack(alignment: .leading, spacing: contentSpacing) { content() }
                        .font(MMDesign.Typography.body)
                        .foregroundColor(MMDesign.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let footer {
                Text(footer)
                    .font(MMDesign.Typography.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineSpacing(3)
                    .padding(.leading, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
