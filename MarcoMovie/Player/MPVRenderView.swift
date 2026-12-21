import SwiftUI
import UIKit

/// mpv 渲染视图的 SwiftUI 包装。
///
/// 真实现时返回引擎终身持有的 `MPVMetalView`（同一 CAMetalLayer，
/// wid 绑定不失效）；占位实现时只是一块黑底，错误提示由 PlayerView 叠加。
struct MPVRenderView: UIViewRepresentable {
    let engine: MPVPlayerEngine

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
        // 小窗↔全屏移交/旋转后 SwiftUI 改 frame 不保证触发
        // layoutSubviews，drawableSize 停留在旧尺寸时画面只占
        // 左上局部（复验收全屏截图实测）。强制布局同步 drawable。
        uiView.setNeedsLayout()
        uiView.layoutIfNeeded()
        engine.metalView.refreshSurfaceReady()
        #endif
    }
}
