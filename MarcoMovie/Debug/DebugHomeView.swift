// MarcoMovie Debug · 调试入口页
// 汇总后台保活、DLNA 发现、更新链、环境信息与日志五个调试工具。
// LogView 由 Logging 层提供（同名类型），本文件不重复定义。
// 本页不自带导航容器，依赖主 App 的导航栈。

import SwiftUI

struct DebugHomeView: View {
    var body: some View {
        List {
            Section(header: Text("后台与局域网")) {
                NavigationLink {
                    KeepAliveView()
                } label: {
                    Label("后台保活测试", systemImage: "waveform")
                }
                NavigationLink {
                    DLNAView()
                } label: {
                    Label("DLNA 发现测试", systemImage: "tv")
                }
            }
            Section(header: Text("更新与环境")) {
                NavigationLink {
                    UpdateChainView()
                } label: {
                    Label("更新链测试", systemImage: "arrow.down.circle")
                }
                NavigationLink {
                    EnvironmentView()
                } label: {
                    Label("环境信息", systemImage: "info.circle")
                }
            }
            Section(header: Text("日志")) {
                NavigationLink {
                    LogView()
                } label: {
                    Label("日志", systemImage: "doc.text")
                }
            }
        }
        .navigationTitle("调试")
    }
}
