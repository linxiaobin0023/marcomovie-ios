import SwiftUI

@main
struct MarcoMovieApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = AppStore.shared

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
