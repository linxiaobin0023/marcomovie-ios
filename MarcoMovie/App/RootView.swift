import SwiftUI

/// 根视图：五 Tab。各 Tab 内部自带 NavigationStack，互不干扰导航状态。
struct RootView: View {
    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("首页", systemImage: "house") }
                .tag(0)
            SearchView()
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                .tag(1)
            FavoritesView()
                .tabItem { Label("收藏", systemImage: "star") }
                .tag(2)
            DownloadsView()
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }
                .tag(3)
            ProfileView()
                .tabItem { Label("我的", systemImage: "person.circle") }
                .tag(4)
        }
    }
}
