import SwiftUI

/// 动效组件（借鉴 React Bits / Aceternity / Motion Primitives / Cult UI /
/// Animate UI 的动效原理，按 D4 Muse Glass 黑白灰克制重写，不复制代码）。
/// 全部尊重 Reduce Motion；统一 spring 约 0.35s。
/// 无障碍大字体下逐字排版改普通换行文本，避免横向溢出。

// MARK: - 1. BlurText / Text Effect：逐词模糊浮现

struct MMBlurRevealText: View {
    let text: String
    var font: Font = MMDesign.Typography.scaled(size: 34, weight: .bold, relativeTo: .largeTitle)
    var color: Color = MMDesign.textPrimary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var shown = false

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                Text(text)
                    .font(font)
                    .foregroundColor(color)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let words = text.split(separator: "\n", omittingEmptySubsequences: false)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(words.enumerated()), id: \.offset) { lineIndex, line in
                        HStack(spacing: 0) {
                            ForEach(Array(line.enumerated()), id: \.offset) { charIndex, char in
                                Text(String(char))
                                    .font(font)
                                    .foregroundColor(color)
                                    .blur(radius: shown || reduceMotion ? 0 : 8)
                                    .opacity(shown || reduceMotion ? 1 : 0)
                                    .offset(y: shown || reduceMotion ? 0 : 10)
                                    .animation(
                                        reduceMotion
                                            ? nil
                                            : .spring(response: 0.55, dampingFraction: 0.85)
                                                .delay(Double(lineIndex * 6 + charIndex) * 0.035),
                                        value: shown)
                            }
                        }
                    }
                }
            }
        }
        .onAppear { shown = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

// MARK: - 2. ShinyText / Glare / Shine：克制微光扫过

struct MMShineModifier: ViewModifier {
    var cornerRadius: CGFloat = 27
    var repeating: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.mmAccessibilityRevision) private var accessibilityRevision
    @State private var phase: CGFloat = -1.2

    private var shouldShowShine: Bool {
        accessibilityRevision >= 0
            && !reduceMotion
            && !UIAccessibility.isReduceTransparencyEnabled
            && colorSchemeContrast != .increased
    }

    func body(content: Content) -> some View {
        content.overlay {
            if shouldShowShine {
                GeometryReader { geo in
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.28), .clear],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                    .frame(width: geo.size.width * 0.55)
                    .offset(x: phase * geo.size.width * 1.6)
                    .blendMode(.plusLighter)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .allowsHitTesting(false)
                .mmDecorative()
                .onAppear {
                    guard repeating else { return }
                    withAnimation(.easeInOut(duration: 1.6)
                        .delay(0.6)
                        .repeatForever(autoreverses: false)) {
                        phase = 1.6
                    }
                }
            }
        }
    }
}

extension View {
    func mmShine(cornerRadius: CGFloat = 27) -> some View {
        modifier(MMShineModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - 3. Animated Group：交错入场

struct MMStaggerAppear: ViewModifier {
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 16)
            .onAppear {
                if reduceMotion {
                    shown = true
                } else {
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.86)
                        .delay(Double(index) * 0.07)) { shown = true }
                }
            }
    }
}

extension View {
    func mmStaggerAppear(index: Int) -> some View {
        modifier(MMStaggerAppear(index: index))
    }
}
