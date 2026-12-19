import SwiftUI

/// 我的：源管理、设置、调试、日志入口与版本信息。
/// 自绘卡片（不用 List：Section header 系统白块与暖灰割裂）。
struct ProfileView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MMRootHeader(title: "我的")
                MMFormPage {
                    MMFormSection {
                        MMNavRow(title: "源管理",
                                 systemImage: "antenna.radiowaves.left.and.right",
                                 value: store.currentSource?.name ?? "未添加") {
                            SourceListView()
                        }
                        MMFormDivider(inset: 56)
                        MMNavRow(title: "网盘与媒体库",
                                 systemImage: "cloud",
                                 value: store.cloudAccounts.isEmpty ? "未添加" : "\(store.cloudAccounts.count) 个账号") {
                            CloudHomeView()
                        }
                        MMFormDivider(inset: 56)
                        MMNavRow(title: "设置", systemImage: "gearshape") {
                            SettingsView()
                        }
                    }
                    MMFormSection {
                        MMNavRow(title: "调试", systemImage: "wrench.and.screwdriver") {
                            DebugHomeView()
                        }
                        MMFormDivider(inset: 56)
                        MMNavRow(title: "日志", systemImage: "doc.text") {
                            LogView()
                        }
                    }
                    MMFormSection(title: "关于") {
                        HStack {
                            Text("MarcoMovie")
                            Spacer()
                            Text(versionText)
                                .foregroundColor(MMDesign.textSecondary)
                        }
                        .mmFormRow()
                        MMFormDivider(inset: 56)
                        Text("纯本地运行，不内置任何内容源。")
                            .font(.system(size: 13))
                            .foregroundColor(MMDesign.textSecondary)
                            .mmFormRow()
                    }
                }
            }
            .navigationBarHidden(true)
            .mmPageBackground()
        }
    }

    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}
