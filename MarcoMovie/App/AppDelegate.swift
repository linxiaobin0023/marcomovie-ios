import UIKit

/// 仅处理 SwiftUI App 生命周期覆盖不到的系统回调（后台 URLSession 事件等）。
final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppLogger.shared.log("APP", "BingTV 启动")
        // 根 5 Tab 均隐藏系统导航栏，UIAppearance 配置延后到首帧之后执行。
        DispatchQueue.main.async {
            self.configureAppearance()
        }
        // CI 配置兼容自测：仅启动参数带 -MMConfigTest 时动作，正常启动无影响。
        ConfigTestRunner.startIfRequested()
        // CSP JVM 自测：仅启动参数带 -MMCspTest 时动作。
        CspTestRunner.startIfRequested()
        // 仅当存在活跃 HTTP 下载任务时才在首帧后重连会话；无下载任务冷启零触碰 XPC。
        // 存量旧 BT 任务顺带退役（置失败明示不支持，已完成保留可播）。
        let downloads = AppStore.shared.downloads
        if downloads.contains(where: \.isTorrent) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                DownloadManager.shared.retireLegacyTorrentRecords()
            }
        }
        if downloads.contains(where: { !$0.isTorrent && ($0.state == "downloading" || $0.state == "pending") }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                DownloadManager.shared.reconnectBackgroundSessionIfNeeded()
            }
        }
        // 启动 3s 后低优先级后台清一次过期临时目录（zero-lazy-* / mm-shot-* / 过期容器 UUID pycache）
        // 并裁剪海报本地缩略图缓存上限（80MB / 2000 张），零冷启开销。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) {
            let removed = TempStorageCleaner.cleanStaleTempItems()
            let pyRemoved = TempStorageCleaner.cleanStalePythonBytecodeCache()
            let thumbsRemoved = PosterImageLoader.shared.trimDiskThumbCacheIfNeeded()
            if removed + pyRemoved + thumbsRemoved > 0 {
                AppLogger.shared.log("APP", "后台清理过期临时项 \(removed) 个 / 失效 pycache \(pyRemoved) 个 / 超限海报缓存 \(thumbsRemoved) 张")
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
            DownloadManager.shared.attachBackgroundHandler(completionHandler)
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

    /// 全屏目标方向（按影片宽高比决定）：横版横屏、竖版竖屏。
    /// 调用时机必须是 cover 已无动画呈现上屏之后（PlayerView
    /// onAppear）：呈现前收窄 mask 会让详情页因竖屏不再被支持而
    /// 先自己旋转、cover 滑入动画随后才来，双重动画叠出旋转
    /// 残影（「已转横屏动画才出来」）。上屏后收窄 mask 并发单次
    /// 几何旋转请求，整窗只转一次。
    /// requestRotation=false 仅收窄 mask 不请求（竖版影片保持
    /// 竖屏等场景）；true 立即请求旋转。
    static func prepareFullscreen(landscape: Bool, requestRotation: Bool = false) {
        mask = landscape ? .landscape : .portrait
        // 刷新呈现链让新 mask 生效（不触发旋转本身）。
        var vc = windowScene?.keyWindow?.rootViewController
        while let current = vc {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            vc = current.presentedViewController
        }
        if requestRotation {
            apply(landscape ? .landscapeRight : .portrait)
        }
        // 兜底：0.9s 后仍未转到目标方向（host 吞旋转等）再请求；
        // 已转过去则不发，避免打断/重复旋转动画。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            guard mask == (landscape ? .landscape : .portrait),
                  windowScene?.interfaceOrientation.isLandscape != landscape
            else { return }
            apply(landscape ? .landscapeRight : .portrait)
        }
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

/// 过期临时文件清理：定期回收 CSP 懒加载残留目录（zero-lazy-*）与 mpv 临时截图（mm-shot-*），
/// 仅清超过安全年龄阈值的项，避免长期使用占用存储空间。
enum TempStorageCleaner {
    static let targetPrefixes = ["zero-lazy-", "mm-shot-"]

    @discardableResult
    static func cleanStaleTempItems(
        in directory: URL = FileManager.default.temporaryDirectory,
        olderThan maxAge: TimeInterval = 3600,
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var removed = 0
        for url in items {
            let name = url.lastPathComponent
            guard targetPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let stamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if now.timeIntervalSince(stamp) >= maxAge {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    /// 清理 Library/Caches/BingTVPyCache 下属于旧安装容器 UUID 的残留 .pyc 子目录，
    /// 避免每次覆盖安装或 LiveContainer 切换容器后磁盘缓存无限膨胀。
    @discardableResult
    static func cleanStalePythonBytecodeCache() -> Int {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return 0 }
        let pyRoot = caches.appendingPathComponent("BingTVPyCache", isDirectory: true)
        guard fm.fileExists(atPath: pyRoot.path) else { return 0 }
        let currentBundlePath = Bundle.main.bundlePath
        let currentDataPath = caches.deletingLastPathComponent().deletingLastPathComponent().path
        var removed = 0
        // 常见镜像层级：<pyRoot>/.../Containers/<Bundle|Data>/Application/<UUID>
        let targets = [
            "Bundle/Application",
            "Data/Application",
        ]
        guard let enumerator = fm.enumerator(at: pyRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var staleUUIDDirs: [URL] = []
        for case let url as URL in enumerator {
            let path = url.path
            for marker in targets {
                if path.hasSuffix("/\(marker)") {
                    if let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                        for child in children {
                            let uuid = child.lastPathComponent
                            if !currentBundlePath.contains(uuid) && !currentDataPath.contains(uuid) {
                                staleUUIDDirs.append(child)
                            }
                        }
                    }
                    enumerator.skipDescendants()
                }
            }
        }
        for dir in staleUUIDDirs {
            if (try? fm.removeItem(at: dir)) != nil {
                removed += 1
            }
        }
        return removed
    }
}
