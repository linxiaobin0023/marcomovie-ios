import UIKit

/// 仅处理 SwiftUI App 生命周期覆盖不到的系统回调（后台 URLSession 事件等）。
final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppLogger.shared.log("APP", "MarcoMovie 启动")
        // CI 配置兼容自测：仅启动参数带 -MMConfigTest 时动作，正常启动无影响。
        ConfigTestRunner.startIfRequested()
        return true
    }

    /// 后台下载会话事件到达：把 completion handler 转交给下载层，
    /// 由其在处理完事件后调用（系统要求必须调用，否则后续事件不再投递）。
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        AppLogger.shared.log("APP", "后台 URLSession 事件: \(identifier)")
        DebugDownloadManager.shared.backgroundCompletionHandler = completionHandler
    }
}
