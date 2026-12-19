import UIKit

/// 仅处理 SwiftUI App 生命周期覆盖不到的系统回调（后台 URLSession 事件等）。
final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppLogger.shared.log("APP", "BingTV 启动")
        configureAppearance()
        // CI 配置兼容自测：仅启动参数带 -MMConfigTest 时动作，正常启动无影响。
        ConfigTestRunner.startIfRequested()
        // CSP JVM 自测：仅启动参数带 -MMCspTest 时动作。
        CspTestRunner.startIfRequested()
        // 仅当存在历史 BT 或进行中 HTTP 下载任务时才在首帧后唤醒下载/BT 管理器；无任务冷启零触碰。
        let downloads = AppStore.shared.downloads
        let hasTorrents = downloads.contains(where: \.isTorrent)
        let hasActiveHTTP = downloads.contains { !$0.isTorrent && ($0.state == "downloading" || $0.state == "pending") }
        if hasTorrents || hasActiveHTTP {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if hasActiveHTTP { _ = DownloadManager.shared }
                if hasTorrents { TorrentManager.shared.restoreOnLaunch() }
            }
        }
        return true
    }

    /// 导航栏外观统一走 MMDesign 动态色（浅/深自动），
    /// 不再写死黑底白字（此前与 RootView 覆盖竞态，切换 Tab 闪黑/抖动）。
    private func configureAppearance() {
        MMDesign.configureNavigationBar()
    }

    /// 方向锁定：默认竖屏，仅播放页放行横屏（OrientationManager 控制）。
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationManager.mask
    }

    /// 后台下载会话事件到达：把 completion handler 转交给下载层，
    /// 由其在处理完事件后调用（系统要求必须调用，否则后续事件不再投递）。
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        AppLogger.shared.log("APP", "后台 URLSession 事件: \(identifier)")
        if identifier == DownloadManager.sessionIdentifier {
            DownloadManager.shared.backgroundCompletionHandler = completionHandler
        } else {
            DebugDownloadManager.shared.backgroundCompletionHandler = completionHandler
        }
    }
}

/// 方向锁定管理器。
/// 根因修复：此前全屏只 requestGeometryUpdate(.landscapeRight)，
/// 退出播放页从不恢复，Info.plist 又放行横屏，App 整体卡在横屏。
/// 现在 mask 由此统一控制：非播放页恒竖屏，播放页放行横屏，
/// 离开播放页强制请求竖屏并刷新 supportedOrientations。
/// LiveContainer 兼容：guest 场景下 requestGeometryUpdate 可能被 host
/// 吞掉，故同时对 rootViewController 调 setNeedsUpdateOfSupportedInterfaceOrientations，
/// 并延迟重试一次。
enum OrientationManager {
    private(set) static var mask: UIInterfaceOrientationMask = .portrait

    private static var windowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    private static func apply(_ orientations: UIInterfaceOrientationMask) {
        guard let scene = windowScene else { return }
        // 刷新整条呈现链（sheet/fullScreenCover 的 VC 也要刷新，
        // 只刷 root 时呈现层仍按旧 mask 锁竖屏，请求被系统忽略）。
        var vc = scene.keyWindow?.rootViewController
        while let current = vc {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            vc = current.presentedViewController
        }
        // 旋转动画由系统几何更新自带；此前用 UIView.animate 包住请求
        // 完全无效（requestGeometryUpdate 是异步系统事务，不是可动画
        // 属性，layoutIfNeeded 在旋转发生前执行），且呈现动画期间发
        // 请求会被系统合并成瞬间跳变。正确做法：等呈现完成再单独
        // 发请求（PlayerView 延迟调用），系统旋转动画才可见。
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { error in
            AppLogger.shared.log("ORIENT", "geometry update failed: \(error)")
        }
    }

    /// 进入播放页：放行横屏（不强制旋转，用户转手机或点全屏才横）。
    static func allowLandscape() {
        mask = [.portrait, .landscapeLeft, .landscapeRight]
        windowScene?.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    /// 强制横屏（进全屏播放页）：mask 只留横屏再请求旋转，
    /// 否则 mask 含竖屏时系统可合法拒绝旋转（模拟器/真机均如此）。
    static func forceLandscape() {
        mask = .landscape
        apply(.landscapeRight)
        // 重试只在仍未转过去时发（防 host 吞请求）；无条件重试会
        // 打断正在进行的系统旋转动画，造成硬跳/看不到动画。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if mask == .landscape,
               windowScene?.interfaceOrientation.isLandscape != true {
                apply(.landscapeRight)
            }
        }
    }

    /// 全屏按钮：竖→横（强制）、横→竖（放行后请求竖屏）。
    static func toggleFullscreen() {
        let isLandscape = windowScene?.interfaceOrientation.isLandscape ?? false
        if isLandscape {
            mask = [.portrait, .landscapeLeft, .landscapeRight]
            apply(.portrait)
        } else {
            forceLandscape()
        }
    }

    /// 离开播放页/点返回：锁回竖屏并强制恢复（重试一次防 host 吞请求）。
    static func restorePortrait() {
        mask = .portrait
        apply(.portrait)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if mask == .portrait,
               windowScene?.interfaceOrientation.isPortrait != true {
                apply(.portrait)
            }
        }
    }
}
