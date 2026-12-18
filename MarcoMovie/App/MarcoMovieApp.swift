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
                // D4 定调：浅深双色跟随系统，不强制深色。
        }
    }
}
