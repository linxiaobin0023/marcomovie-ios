import SwiftUI
import UIKit

/// mpv 渲染视图的 SwiftUI 包装。
///
/// 真实现时返回引擎终身持有的 `MPVMetalView`（同一 CAMetalLayer，
/// wid 绑定不失效）；占位实现时只是一块黑底，错误提示由 PlayerView 叠加。
struct MPVRenderView: UIViewRepresentable {
    let engine: MPVPlayerEngine

    final class Coordinator {
        var lastBounds: CGRect = .zero
        var lastWindowId: ObjectIdentifier?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        #if MM_MPV_ENGINE
        return engine.metalView
        #else
        let view = UIView()
        view.backgroundColor = .black
        return view
        #endif
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        #if MM_MPV_ENGINE
        // 仅当 bounds 或宿主窗口真正变化（小窗↔全屏移交/旋转）时才同步 layout，
        // 消除常规状态刷新触发的同步 layoutIfNeeded() 主线程卡顿。
        let currentWindowId = uiView.window.map(ObjectIdentifier.init)
        if uiView.bounds != context.coordinator.lastBounds
            || currentWindowId != context.coordinator.lastWindowId {
            context.coordinator.lastBounds = uiView.bounds
            context.coordinator.lastWindowId = currentWindowId
            uiView.setNeedsLayout()
            uiView.layoutIfNeeded()
            engine.metalView.refreshSurfaceReady()
        }
        #endif
    }
}
