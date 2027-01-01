import SwiftUI

/// 我的：下载、源管理、设置、调试、日志入口与版本信息。
/// 自绘卡片（不用 List：Section header 系统白块与暖灰割裂）。
/// 下载原为独立 Tab，2026-12-23 迁入本页（短剧占用其 Tab 位）；
/// 下载活跃数角标放在本页入口右侧值（「N 个下载中」），不放 Tab 上：
/// RootView 按性能纪律只订阅根壳低频状态，为 Tab 角标订阅 downloads
/// 会让下载进度 tick 重算根视图树；本页本就订阅 AppStore，零额外成本，
/// 且与源管理（当前源名）/网盘（账号数）的右侧值口径一致。
struct ProfileView: View {
    @EnvironmentObject private var store: AppStore
    /// 外部导航路径（RootView 持有）：旧下载深链预推 .downloads。
    /// 截图模式等独立使用时为 nil，走本地 path（同 FavoritesView 模式）。
    private var externalPath: Binding<[MMProfileRoute]>?
    @State private var localPath: [MMProfileRoute] = []

    init(externalPath: Binding<[MMProfileRoute]>? = nil) {
        self.externalPath = externalPath
    }

    private var pathBinding: Binding<[MMProfileRoute]> {
        externalPath ?? $localPath
    }

    var body: some View {
        NavigationStack(path: pathBinding) {
            VStack(spacing: 0) {
                MMRootHeader(title: "我的")
                MMFormPage {
                    MMFormSection {
                        MMNavRow(title: "下载",
                                 systemImage: "arrow.down.circle",
                                 value: DownloadsEntrySummary.valueText(records: store.downloads),
                                 accessibilityHint: "打开下载列表") {
                            DownloadsView()
                        }
                        MMFormDivider(inset: 56)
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
                        // 插件源入口只要装了插件源就常显：此前仅当前源
                        // 是插件源时出现，切到普通源入口消失、账号/更新
                        // 无处可达（Blind Press 2027-01-01）。目标取
                        // 当前插件源，否则第一个已装插件源。
                        if let pluginSource = store.currentSource.flatMap({
                            $0.kind == .hgPlugin ? $0 : nil
                        }) ?? store.sources.first(where: { $0.kind == .hgPlugin }) {
                            MMFormDivider(inset: 56)
                            MMNavRow(title: "插件源",
                                     systemImage: "puzzlepiece.extension",
                                     value: pluginSource.name) {
                                HGPluginHubView(source: pluginSource)
                            }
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
                        HStack(alignment: .firstTextBaseline) {
                            Text("缤果TV BingTV")
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 12)
                            Text(versionText)
                                .foregroundColor(MMDesign.textSecondary)
                                .multilineTextAlignment(.trailing)
                        }
                        .mmFormRow()
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("缤果TV BingTV，版本 \(versionText)")
                        MMFormDivider()
                        HStack(alignment: .firstTextBaseline) {
                            Text("作者")
                            Spacer(minLength: 12)
                            Text("Bing")
                                .foregroundColor(MMDesign.textSecondary)
                        }
                        .mmFormRow()
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("作者，Bing")
                    }
                    MMFormSection(title: "作者声明") {
                        VStack(alignment: .leading, spacing: 14) {
                            declarationText("缤果TV（BingTV）由 Bing 独立开发，仅供个人学习与自用。")
                            declarationBlock(
                                title: "版权声明",
                                body: "© 2026 Bing，保留所有权利。未经作者许可，不得复制、分发或用于商业用途。本应用所含第三方开源组件的版权归其各自权利方所有，并遵循相应开源许可。"
                            )
                            declarationBlock(
                                title: "免责声明",
                                body: "缤果TV（BingTV）为纯本地工具，不内置、不提供、不存储任何影视内容及内容源；所有内容均来自用户自行导入的第三方源，其版权归相应权利方所有。用户应确保使用行为符合所在地法律法规；因使用第三方内容源产生的任何争议或责任，由用户自行承担，与作者无关。"
                            )
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .navigationBarHidden(true)
            .mmShowTabBar() // 根页恢复底栏（下载/设置等二级页返回自愈）
            .mmPageBackground()
            .navigationDestination(for: MMProfileRoute.self) { route in
                switch route {
                case .downloads:
                    DownloadsView()
                }
            }
        }
    }

    private func declarationBlock(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityAddTraits(.isHeader)
            declarationText(body)
        }
    }

    private func declarationText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(MMDesign.textSecondary)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var versionText: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }
}
