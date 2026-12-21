// MarcoMovie Debug · 调试入口页
// 汇总后台保活、DLNA 发现、更新链、环境信息与日志五个调试工具。
// LogView 由 Logging 层提供（同名类型），本文件不重复定义。
// 本页不自带导航容器，依赖主 App 的导航栈。

import SwiftUI

struct DebugHomeView: View {
    var body: some View {
        MMFormPage {
            MMFormSection(title: "后台与局域网") {
                MMNavRow(title: "后台保活测试", systemImage: "waveform") { KeepAliveView() }
                MMFormDivider(inset: 56)
                MMNavRow(title: "DLNA 发现测试", systemImage: "tv") { DLNAView() }
            }
            MMFormSection(title: "更新与环境") {
                MMNavRow(title: "更新链测试", systemImage: "arrow.down.circle") { UpdateChainView() }
                MMFormDivider(inset: 56)
                MMNavRow(title: "环境信息", systemImage: "info.circle") { EnvironmentView() }
            }
            MMFormSection(title: "日志") {
                MMNavRow(title: "日志", systemImage: "doc.text") { LogView() }
            }
        }
        .navigationTitle("调试")
        .mmNavigationBar()
        .mmHideTabBar()
    }
}
