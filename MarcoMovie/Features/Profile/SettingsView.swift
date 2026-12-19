import SwiftUI

/// 设置：后台保活、更新 feed、播放器偏好、日志入口。改动即时保存。
struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = AppSettings()
    @State private var aiTestState: String? = nil
    @State private var aiTesting = false

    private struct AIPreset: Identifiable {
        var id: String { name }
        var name: String
        var baseURL: String
        var model: String
    }

    private let aiPresets: [AIPreset] = [
        .init(name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini"),
        .init(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        .init(name: "Moonshot", baseURL: "https://api.moonshot.cn/v1", model: "moonshot-v1-8k"),
        .init(name: "通义千问", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus"),
        .init(name: "Ollama 本地", baseURL: "http://localhost:11434/v1", model: "llama3.1"),
    ]

    var body: some View {
        MMFormPage {
            MMFormSection(title: "外观",
                          footer: "默认跟随系统；也可固定浅色或深色，立即生效。", card: false) {
                MMSegmented(options: MMAppearanceMode.allCases.map { ($0.rawValue, $0.title) },
                            selection: binding(\.appearanceMode))
                }
            MMFormSection(title: "保活",
                          footer: "开启后以静音音频保持后台运行，避免下载/解析被系统挂起。在 LiveContainer 中需 host 同时声明 audio 后台模式。") {
                MMToggleRow(title: "后台保活", isOn: binding(\.keepAliveEnabled))
            }
            MMFormSection(title: "播放",
                          footer: "关闭则使用系统 AVPlayer。MPV 对格式与字幕兼容性更好。") {
                MMToggleRow(title: "优先 MPV 播放器", isOn: binding(\.preferMPVPlayer))
            }
            MMFormSection(title: "更新",
                          footer: "填写后可检查 App 更新（经 livecontainer://install 安装）。留空不检查。") {
                MMTextFieldRow(placeholder: "更新 feed 地址（可空）", text: $draft.updateFeedURL,
                               keyboard: .URL) { store.saveSettings(draft) }
            }
            BackupSection()
            MMFormSection(title: "WebDAV 同步",
                          footer: "坚果云填 https://dav.jianguoyun.com/dav/MarcoMovie/ 并使用应用密码。密码加密存储。") {
                MMTextFieldRow(placeholder: "WebDAV 地址", text: $draft.webdavURL,
                               keyboard: .URL) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "WebDAV 账号", text: $draft.webdavUsername) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "WebDAV 应用密码", text: $draft.webdavPassword,
                               secure: true) { store.saveSettings(draft) }
            }
            MMFormSection(title: "TMDB 元数据",
                          footer: "自填 Key 后详情页显示 TMDB 海报、简介与评分（themoviedb.org 免费申请）。Key 加密存储。留空不启用。") {
                MMTextFieldRow(placeholder: "TMDB API Key / Read Access Token", text: $draft.tmdbAPIKey,
                               secure: true) { store.saveSettings(draft) }
            }
            MMFormSection(title: "弹幕与字幕",
                          footer: "在线弹幕走弹弹Play（doc.dandanplay.com 申请 AppId/AppSecret）；字幕搜索走 assrt（assrt.net 用户页 Token）与 OpenSubtitles（opensubtitles.com/consumers 申请 API Key，下载需填账号密码）。全部加密存储，留空不启用。") {
                MMTextFieldRow(placeholder: "弹弹Play AppId", text: $draft.dandanplayAppId) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "弹弹Play AppSecret", text: $draft.dandanplayAppSecret,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "assrt Token（射手网）", text: $draft.assrtToken,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "OpenSubtitles API Key", text: $draft.openSubtitlesApiKey,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "OpenSubtitles 账号（下载需要）", text: $draft.openSubtitlesUsername) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "OpenSubtitles 密码", text: $draft.openSubtitlesPassword,
                               secure: true) { store.saveSettings(draft) }
            }
            MMFormSection(title: "AI 助手（自带 Key）",
                          footer: "填好后首页可 AI 挑片、搜索可 AI 理解、详情可问剧情。支持 OpenAI / DeepSeek / Moonshot / 通义等 OpenAI 兼容接口，Ollama 本地 Key 随便填一个。Key 加密存储；留空不启用、不发任何请求。只在你点 AI 功能时才把片名/观看记录发给该接口。") {
                Menu {
                    ForEach(aiPresets) { preset in
                        Button(preset.name) {
                            draft.aiBaseURL = preset.baseURL
                            draft.aiModel = preset.model
                            store.saveSettings(draft)
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text("服务预设")
                        Spacer()
                        Text(aiPresets.first(where: { $0.baseURL == draft.aiBaseURL })?.name ?? "自定义")
                            .foregroundColor(MMDesign.textSecondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(MMDesign.textTertiary)
                    }
                    .mmFormRow()
                }
                MMFormDivider()
                MMTextFieldRow(placeholder: "接口地址（OpenAI 兼容）", text: $draft.aiBaseURL,
                               keyboard: .URL) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "API Key", text: $draft.aiAPIKey,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMTextFieldRow(placeholder: "模型名，如 gpt-4o-mini", text: $draft.aiModel) { store.saveSettings(draft) }
                MMFormDivider()
                MMActionRow(title: aiTesting ? "测试中…" : "测试连接",
                            disabled: aiTesting) {
                    Task { await testAI() }
                }
                if let aiTestState {
                    MMFormDivider()
                    Text(aiTestState)
                        .font(.system(size: 13))
                        .foregroundColor(aiTestState.hasPrefix("连接成功") ? MMDesign.success : MMDesign.danger)
                        .mmFormRow()
                }
            }
            MMFormSection {
                MMNavRow(title: "日志", systemImage: "doc.text") { LogView() }
            }
        }
        .navigationTitle("设置")
        .mmNavigationBar()
        .onAppear { draft = store.settings }
        .onDisappear {
            if draft != store.settings { store.saveSettings(draft) }
        }
    }

    private func testAI() async {
        store.saveSettings(draft)
        aiTesting = true
        aiTestState = nil
        defer { aiTesting = false }
        do {
            let reply = try await AIService.testConnection(
                config: AIConfig(baseURL: draft.aiBaseURL,
                                 apiKey: draft.aiAPIKey,
                                 model: draft.aiModel))
            aiTestState = "连接成功，模型回复：\(reply)"
        } catch {
            aiTestState = error.localizedDescription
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
