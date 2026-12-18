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

    func updateUIView(_ uiView: UIView, context: Context) {}
}
