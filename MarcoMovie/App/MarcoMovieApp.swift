import SwiftUI

@main
struct MarcoMovieApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = AppStore.shared

    init() {
        // 验收/截图启动参数覆盖（无参数不动作）：-MMPreferMPV 0|1、
        // -MMAppearance light|dark|system，进页预缓冲前生效。
        var settings = AppStore.shared.settings
        var changed = false
        if let v = AcceptanceMode.arg("-MMPreferMPV") {
            settings.preferMPVPlayer = (v == "1"); changed = true
        }
        if let v = AcceptanceMode.arg("-MMAppearance") {
            settings.appearanceMode = v; changed = true
        }
        if changed { AppStore.shared.saveSettings(settings) }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .tint(Theme.accent)
                // 外观：默认跟随系统，设置里可切浅色/深色（持久化）。
                .preferredColorScheme(MMAppearanceMode(rawValue: store.settings.appearanceMode)?.colorScheme)
        }
    }
}
