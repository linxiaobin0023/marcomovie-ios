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

// MARK: - 4. TiltedCard / Tilt / Glare Card：按压轻倾斜 + 反光

struct MMTiltGlareModifier: ViewModifier {
    var maxDegrees: Double = 5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.mmAccessibilityRevision) private var accessibilityRevision
    @State private var drag: CGSize = .zero
    @State private var pressing = false

    private var glareOpacity: Double {
        if accessibilityRevision < 0 || reduceMotion || UIAccessibility.isReduceTransparencyEnabled
            || colorSchemeContrast == .increased {
            return 0
        }
        return pressing ? 0.20 : 0
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                LinearGradient(
                    colors: [.white.opacity(glareOpacity), .clear],
                    startPoint: UnitPoint(x: 0.5 + drag.width / 400, y: 0),
                    endPoint: UnitPoint(x: 0.5 - drag.width / 400, y: 1))
                .allowsHitTesting(false)
                .mmDecorative()
            }
            .rotation3DEffect(
                .degrees(reduceMotion ? 0 : Double(-drag.height) / 14),
                axis: (x: 1, y: 0, z: 0), perspective: 0.6)
            .rotation3DEffect(
                .degrees(reduceMotion ? 0 : Double(drag.width) / 14),
                axis: (x: 0, y: 1, z: 0), perspective: 0.6)
            .scaleEffect(pressing && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8), value: drag)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8), value: pressing)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !reduceMotion else { return }
                        pressing = true
                        drag = CGSize(
                            width: max(-70, min(70, value.translation.width)),
                            height: max(-50, min(50, value.translation.height)))
                    }
                    .onEnded { _ in pressing = false; drag = .zero })
    }
}

extension View {
    func mmTiltGlare() -> some View { modifier(MMTiltGlareModifier()) }
}

// MARK: - 5. CountUp / Animated Number：数字滚动

struct MMCountUpText: View {
    let value: Int
    var font: Font = MMDesign.Typography.scaled(size: 15, weight: .semibold, relativeTo: .body)
    var color: Color = MMDesign.textPrimary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayed = 0

    var body: some View {
        Text("\(displayed)")
            .font(font)
            .foregroundColor(color)
            .monospacedDigit()
            .modifier(MMNumericTransition(value: displayed))
            .onAppear {
                if reduceMotion {
                    displayed = value
                } else {
                    withAnimation(.spring(response: 0.9, dampingFraction: 0.9)) {
                        displayed = value
                    }
                }
            }
            .onChange(of: value) { newValue in
                if reduceMotion {
                    displayed = newValue
                } else {
                    withAnimation(.spring(response: 0.6, dampingFraction: 0.9)) {
                        displayed = newValue
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(value)")
    }
}

// MARK: - 备：Magnetic Button 磁吸按压

struct MMMagneticModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGSize = .zero

    func body(content: Content) -> some View {
        content
            .offset(reduceMotion ? .zero : offset)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.7), value: offset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !reduceMotion else { return }
                        offset = CGSize(width: value.translation.width * 0.18,
                                        height: value.translation.height * 0.18)
                    }
                    .onEnded { _ in offset = .zero })
    }
}

extension View {
    func mmMagnetic() -> some View { modifier(MMMagneticModifier()) }
}

/// iOS 16 兼容的数字滚动过渡（numericText 需 iOS 17）。
/// Reduce Motion 时不做数字滚动过渡。
struct MMNumericTransition: ViewModifier {
    let value: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else if #available(iOS 17.0, *) {
            content.contentTransition(.numericText(value: Double(value)))
        } else {
            content.transition(.opacity)
        }
    }
}
