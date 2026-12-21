import SwiftUI
import UIKit

/// FSPlayer 渲染视图的 SwiftUI 包装。
///
/// 真实现时挂载引擎持有的 `FSContainerView`（内部承载 FSMetalView 零拷贝 Metal 层）；
/// 占位实现时返回黑底视图。
struct FSRenderView: UIViewRepresentable {
    let engine: FSPlayerEngine

    final class Coordinator {
        var lastBounds: CGRect = .zero
        var lastWindowId: ObjectIdentifier?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        #if MM_FS_ENGINE
        return engine.containerView
        #else
        let view = UIView()
        view.backgroundColor = .black
        return view
        #endif
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        #if MM_FS_ENGINE
        let currentWindowId = uiView.window.map(ObjectIdentifier.init)
        if uiView.bounds != context.coordinator.lastBounds
            || currentWindowId != context.coordinator.lastWindowId {
            context.coordinator.lastBounds = uiView.bounds
            context.coordinator.lastWindowId = currentWindowId
            uiView.setNeedsLayout()
            uiView.layoutIfNeeded()
            engine.containerView.refreshSurfaceReady()
        }
        #endif
    }
}
