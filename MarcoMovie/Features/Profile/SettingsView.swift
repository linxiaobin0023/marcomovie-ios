import SwiftUI

/// 设置：后台保活、更新 feed、播放器偏好、日志入口。改动即时保存。
struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = AppSettings()

    var body: some View {
        Form {
            Section {
                Toggle("后台保活", isOn: binding(\.keepAliveEnabled))
            } header: {
                Text("保活")
            } footer: {
                Text("开启后以静音音频保持后台运行，避免下载/解析被系统挂起。在 LiveContainer 中需 host 同时声明 audio 后台模式。")
            }

            Section {
                Toggle("优先 MPV 播放器", isOn: binding(\.preferMPVPlayer))
            } header: {
                Text("播放")
            } footer: {
                Text("关闭则使用系统 AVPlayer。MPV 对格式与字幕兼容性更好。")
            }

            Section {
                // 文本框只改 draft，提交/离开页面时保存，避免逐字写盘刷日志。
                TextField("更新 feed 地址（可空）", text: $draft.updateFeedURL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                    .onSubmit { store.saveSettings(draft) }
            } header: {
                Text("更新")
            } footer: {
                Text("填写后可检查 App 更新（经 livecontainer://install 安装）。留空不检查。")
            }

            Section {
                NavigationLink {
                    LogView()
                } label: {
                    Label("日志", systemImage: "doc.text")
                }
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            draft = store.settings
        }
        .onDisappear {
            // feed 文本框未回车也保存，避免改动丢失。
            if draft != store.settings {
                store.saveSettings(draft)
            }
        }
    }

    /// 绑定 draft 字段，写入时同步保存到 AppStore。
    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { draft[keyPath: keyPath] },
            set: { newValue in
                draft[keyPath: keyPath] = newValue
                store.saveSettings(draft)
            }
        )
    }
}
