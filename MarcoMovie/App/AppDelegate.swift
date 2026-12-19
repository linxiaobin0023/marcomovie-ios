import UIKit

/// 仅处理 SwiftUI App 生命周期覆盖不到的系统回调（后台 URLSession 事件等）。
final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppLogger.shared.log("APP", "MarcoMovie 启动")
        configureAppearance()
        // CI 配置兼容自测：仅启动参数带 -MMConfigTest 时动作，正常启动无影响。
        ConfigTestRunner.startIfRequested()
        // CSP JVM 自测：仅启动参数带 -MMCspTest 时动作。
        CspTestRunner.startIfRequested()
        // BT 任务恢复（无 BT 记录时内部直接返回）。
        TorrentManager.shared.restoreOnLaunch()
        return true
    }

    /// 导航栏与安卓版对齐：bgCanvas 底、无分隔线、大标题粗体。
    private func configureAppearance() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor(hex: 0x0A0B0E)
        appearance.shadowColor = .clear
        appearance.titleTextAttributes = [
            .foregroundColor: UIColor(hex: 0xF3F5F9),
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
        ]
        appearance.largeTitleTextAttributes = [
            .foregroundColor: UIColor(hex: 0xF3F5F9),
            .font: UIFont.systemFont(ofSize: 28, weight: .bold),
        ]
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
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
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { error in
            AppLogger.shared.log("ORIENT", "geometry update failed: \(error)")
        }
    }

    /// 进入播放页：放行横屏（不强制旋转，用户转手机或点全屏才横）。
    static func allowLandscape() {
        mask = [.portrait, .landscapeLeft, .landscapeRight]
        windowScene?.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    /// 全屏按钮：竖→横、横→竖。
    static func toggleFullscreen() {
        allowLandscape()
        let isLandscape = windowScene?.interfaceOrientation.isLandscape ?? false
        apply(isLandscape ? .portrait : .landscapeRight)
    }

    /// 离开播放页/点返回：锁回竖屏并强制恢复（重试一次防 host 吞请求）。
    static func restorePortrait() {
        mask = .portrait
        apply(.portrait)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { apply(.portrait) }
    }
}
