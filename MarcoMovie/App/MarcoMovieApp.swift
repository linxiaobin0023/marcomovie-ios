import SwiftUI

@main
struct MarcoMovieApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// 仅订阅根壳极低频状态（外观/引导），不订阅整个 AppStore，避免播片/下载更新重建根视图树。
    @StateObject private var shell = AppStore.shared.shell

    init() {
        // 验收/截图启动参数覆盖（无参数不动作）：-MMPreferMPV 0|1、
        // -MMAppearance light|dark|system，进页预缓冲前生效。
        var settings = AppStore.shared.settings
        var changed = false
        if let v = AcceptanceMode.arg("-MMPreferMPV") {
            settings.preferMPVPlayer = (v == "1"); changed = true
        }
        if let v = AcceptanceMode.arg("-MMPreferFS") {
            settings.preferFSPlayer = (v == "1"); changed = true
        }
        if let v = AcceptanceMode.arg("-MMAppearance") {
            settings.appearanceMode = v; changed = true
        }
        if changed { AppStore.shared.saveSettings(settings) }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(AppStore.shared)
                .tint(Theme.accent)
                // 通过 UIWindow.overrideUserInterfaceStyle 应用全局浅/深外观，
                // 不在外层用 .preferredColorScheme 硬锁，确保 DetailView 等纯黑沉浸页
                // 自身的 .preferredColorScheme(.dark) 仍能把顶部状态栏切为白字。
                .mmWindowAppearance(shell.appearanceMode)
        }
    }
}
