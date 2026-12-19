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
