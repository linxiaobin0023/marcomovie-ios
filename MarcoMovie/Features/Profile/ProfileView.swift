import SwiftUI

/// 我的：源管理、设置、调试、日志入口与版本信息。
/// DebugHomeView 由 Debug 层提供。
struct ProfileView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Text("我的")
                        .font(MMDesign.Typography.largeTitle)
                        .foregroundColor(MMDesign.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.top, 8)
                .padding(.bottom, 4)
            List {
                Section {
                    NavigationLink {
                        SourceListView()
                    } label: {
                        HStack {
                            Label("源管理", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            Text(store.currentSource?.name ?? "未添加")
                                .font(Theme.captionFont)
                                .foregroundColor(Theme.secondaryText)
                        }
                    }
                    NavigationLink {
                        CloudHomeView()
                    } label: {
                        HStack {
                            Label("网盘与媒体库", systemImage: "cloud")
                            Spacer()
                            Text(store.cloudAccounts.isEmpty ? "未添加" : "\(store.cloudAccounts.count) 个账号")
                                .font(Theme.captionFont)
                                .foregroundColor(Theme.secondaryText)
                        }
                    }
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                }

                Section {
                    NavigationLink {
                        DebugHomeView()
                    } label: {
                        Label("调试", systemImage: "wrench.and.screwdriver")
                    }
                    NavigationLink {
                        LogView()
                    } label: {
                        Label("日志", systemImage: "doc.text")
                    }
                }

                Section("关于") {
                    HStack {
                        Text("MarcoMovie")
                        Spacer()
                        Text(versionText)
                            .foregroundColor(Theme.secondaryText)
                    }
                    Text("纯本地运行，不内置任何内容源。")
                        .font(Theme.captionFont)
                        .foregroundColor(Theme.secondaryText)
                }
            }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .mmNavigationBar()
            .mmPageBackground()
        }
    }

    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}
