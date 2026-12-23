import SwiftUI
import UIKit

/// 设置：后台保活、更新 feed、播放器偏好、日志入口。改动即时保存。
struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = AppSettings()
    @State private var draftSaveTask: Task<Void, Never>? = nil
    @State private var aiTestState: String? = nil
    @State private var aiTesting = false
    @State private var updateChecking = false
    @State private var updateState: String? = nil
    @State private var updateInstallURL: String? = nil
    @State private var expandedNotes: Set<String> = []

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
                    .accessibilityLabel("外观")
                }
            MMFormSection(title: "保活",
                          footer: "只在下载/BT 进行中保活，结束自动停止。") {
                MMToggleRow(title: "下载时后台保活", isOn: keepAliveBinding)
                MMFormDivider()
                settingsNote(id: "keepAlive", title: "保活说明",
                             detail: "仅在下载/BT 进行中以静音音频保持后台运行，下载结束自动停止，不会常驻保活；关闭开关立即停止下载开启的保活。在 LiveContainer 中需 host 同时声明 audio 后台模式。")
            }
            MMFormSection(title: "播放",
                          footer: "硬解默认开启；解不了自动软解兜底。") {
                MMToggleRow(title: "优先 MPV 播放器", isOn: binding(\.preferMPVPlayer))
                #if MM_FS_ENGINE
                MMFormDivider()
                MMToggleRow(title: "优先 FSPlayer 播放器（实验）", isOn: binding(\.preferFSPlayer))
                #endif
                MMFormDivider()
                MMToggleRow(title: "硬件解码 (VideoToolbox)", isOn: binding(\.mpvHardwareDecode))
                MMFormDivider()
                MMToggleRow(title: "首帧加速（双线竞速/预缓冲）", isOn: binding(\.firstFrameRaceEnabled))
                MMFormDivider()
                MMToggleRow(title: "蜂窝网络也竞速预拉", isOn: binding(\.firstFrameRaceOnCellular))
                MMFormDivider()
                MMToggleRow(title: "HLS 并发分片预拉", isOn: binding(\.hlsPrefetchEnabled))
                MMFormDivider()
                MMToggleRow(title: "网盘多连接加速", isOn: binding(\.cloudAccelEnabled))
                MMFormDivider()
                settingsNote(id: "playback", title: "播放说明",
                             detail: "关闭优先 MPV 时，MP4/HLS 走系统 AVPlayer 硬解秒播，不兼容格式自动切 MPV。mpv/FSPlayer 默认开启 VideoToolbox 硬解。HLS 并发分片预拉会在播放 M3U8 时后台 3–4 路预拉后续分片，减少慢速线路卡顿；关闭即回退直连，AirPlay 投屏需要时可关。网盘多连接加速对夸克/UC 等网盘大文件多连接并行拉取，突破单连接限速；蜂窝网络自动降档连接数。")
            }
            MMFormSection(title: "更新",
                          footer: "只在点「检查更新」时请求；留空不检查。") {
                MMLabeledFieldRow(label: "更新 feed 地址", placeholder: "https://…（可空）", text: $draft.updateFeedURL,
                               keyboard: .URL) { store.saveSettings(draft) }
                MMFormDivider()
                MMActionRow(title: updateChecking ? "检查中…" : "检查更新",
                            disabled: updateChecking
                                || draft.updateFeedURL.trimmingCharacters(in: .whitespaces).isEmpty) {
                    Task { await checkUpdate() }
                }
                if let updateState {
                    MMFormDivider()
                    Text(updateState)
                        .font(.footnote)
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .mmFormRow()
                }
                if updateInstallURL != nil {
                    MMFormDivider()
                    MMActionRow(title: "安装新版（经 LiveContainer）") { installUpdate() }
                }
                MMFormDivider()
                settingsNote(id: "updateFeed", title: "更新说明",
                             detail: "feed 为 https JSON，如 {\"version\":\"1.2.0\",\"url\":\"https://…/BingTV.ipa\"}，也兼容 GitHub Release 的 tag_name/assets。不会自动检查更新。")
            }
            BackupSection()
            MMFormSection(title: "WebDAV 同步",
                          footer: "须使用 https；密码加密存储。") {
                MMLabeledFieldRow(label: "WebDAV 地址", placeholder: "https://…", text: $draft.webdavURL,
                               keyboard: .URL) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "WebDAV 账号", placeholder: "输入账号", text: $draft.webdavUsername) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "WebDAV 应用密码", placeholder: "输入应用密码", text: $draft.webdavPassword,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                settingsNote(id: "webdav", title: "WebDAV 说明",
                             detail: "坚果云填 https://dav.jianguoyun.com/dav/MarcoMovie/ 并使用应用密码。局域网 http 每次同步需二次确认，公网 http 会被拒绝。")
            }
            MMFormSection(title: "TMDB 元数据",
                          footer: "Key 加密存储，留空不启用。") {
                MMLabeledFieldRow(label: "TMDB API Key / Read Access Token", placeholder: "输入 Key 或 Token", text: $draft.tmdbAPIKey,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                settingsNote(id: "tmdb", title: "TMDB 说明",
                             detail: "自填 Key 后详情页显示 TMDB 海报、简介与评分，可在 themoviedb.org 免费申请。")
            }
            MMFormSection(title: "弹幕与字幕",
                          footer: "全部加密存储，留空不启用。") {
                MMLabeledFieldRow(label: "弹弹Play AppId", placeholder: "输入 AppId", text: $draft.dandanplayAppId) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "弹弹Play AppSecret", placeholder: "输入 AppSecret", text: $draft.dandanplayAppSecret,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "assrt Token（射手网）", placeholder: "输入 Token", text: $draft.assrtToken,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "OpenSubtitles API Key", placeholder: "输入 API Key", text: $draft.openSubtitlesApiKey,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "OpenSubtitles 账号（下载需要）", placeholder: "输入账号", text: $draft.openSubtitlesUsername) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "OpenSubtitles 密码", placeholder: "输入密码", text: $draft.openSubtitlesPassword,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                settingsNote(id: "danmaku", title: "弹幕与字幕说明",
                             detail: "在线弹幕走弹弹Play，可在 doc.dandanplay.com 申请 AppId/AppSecret；字幕搜索走 assrt（assrt.net 用户页 Token）与 OpenSubtitles（opensubtitles.com/consumers 申请 API Key，下载需填账号密码）。")
            }
            MMFormSection(title: "AI 助手（自带 Key）",
                          footer: "Key 加密存储；留空不启用、不发任何请求。") {
                Menu {
                    ForEach(aiPresets) { preset in
                        Button(preset.name) {
                            draft.aiBaseURL = preset.baseURL
                            draft.aiModel = preset.model
                            // 换服务商清空旧 Key，避免把旧 Key 发给新服务商。
                            draft.aiAPIKey = ""
                            store.saveSettings(draft)
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text("服务预设")
                        Spacer()
                        Text(aiPresets.first(where: { $0.baseURL == draft.aiBaseURL })?.name ?? "自定义")
                            .foregroundColor(MMDesign.textSecondary)
                            .multilineTextAlignment(.trailing)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(MMDesign.textTertiary)
                            .accessibilityHidden(true)
                    }
                    .mmFormRow()
                }
                .accessibilityLabel("AI 服务预设")
                .accessibilityValue(aiPresets.first(where: { $0.baseURL == draft.aiBaseURL })?.name ?? "自定义")
                .accessibilityHint("切换服务商会清空旧 API Key")
                MMFormDivider()
                MMLabeledFieldRow(label: "接口地址（OpenAI 兼容）", placeholder: "https://…/v1", text: $draft.aiBaseURL,
                               keyboard: .URL) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "API Key", placeholder: "输入 API Key", text: $draft.aiAPIKey,
                               secure: true) { store.saveSettings(draft) }
                MMFormDivider()
                MMLabeledFieldRow(label: "模型名", placeholder: "如 gpt-4o-mini", text: $draft.aiModel) { store.saveSettings(draft) }
                MMFormDivider()
                MMActionRow(title: aiTesting ? "测试中…" : "测试连接",
                            disabled: aiTesting) {
                    Task { await testAI() }
                }
                if let aiTestState {
                    MMFormDivider()
                    Text(aiTestState)
                        .font(.footnote)
                        .foregroundColor(aiTestState.hasPrefix("连接成功") ? MMDesign.success : MMDesign.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .mmFormRow()
                }
                MMFormDivider()
                settingsNote(id: "ai", title: "AI 助手说明",
                             detail: "填好后首页可 AI 挑片、搜索可 AI 理解、详情可问剧情。支持 OpenAI、DeepSeek、Moonshot、通义等 OpenAI 兼容接口，Ollama 本地 Key 可随便填一个。只在你点 AI 功能时，才把片名和观看记录发给该接口。")
            }
            MMFormSection {
                MMNavRow(title: "日志", systemImage: "doc.text") { LogView() }
            }
        }
        .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .navigationTitle("设置")
        .mmNavigationBar()
        .mmHideTabBar()
        .onAppear { draft = store.settings }
        // 文本输入防抖 350ms 落盘（避免每敲一个字符都全局广播 + 7 密钥加密重写 store.json），
        // 离开页面、回车提交、切开关或点测试/检查按钮时立即落盘确保最新值立即可见。
        .onChange(of: draft) { newDraft in
            draftSaveTask?.cancel()
            guard newDraft != store.settings else { return }
            draftSaveTask = Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if draft != store.settings { store.saveSettings(draft) }
                }
            }
        }
        // 备份恢复等外部改动同步回草稿，退出页时旧草稿不能整包盖回去。
        .onChange(of: store.settings) { newSettings in
            if draft != newSettings { draft = newSettings }
        }
        .onDisappear {
            draftSaveTask?.cancel()
            if draft != store.settings { store.saveSettings(draft) }
        }
    }

    /// 长说明默认折叠，避免设置页变成脚注墙；风险与隐私说明仍可展开查看。
    private func settingsNote(id: String, title: String, detail: String) -> some View {
        let expanded = expandedNotes.contains(id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withMMAnimation(MMDesign.Motion.spring) {
                    if expanded {
                        expandedNotes.remove(id)
                    } else {
                        expandedNotes.insert(id)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Text("说明")
                        .font(.subheadline)
                        .foregroundColor(MMDesign.textPrimary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(MMDesign.textSecondary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(MMRowPressStyle())
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            .accessibilityHint(expanded ? "收起\(title)" : "展开\(title)")
            if expanded {
                Text(detail)
                    .font(.footnote)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
            }
        }
    }

    /// 保活开关即时生效：开启且有活跃下载立即保活，关闭立即停止
    /// 下载开启的保活（不再只是「下次下载才生效」的假开关）。
    private var keepAliveBinding: Binding<Bool> {
        Binding(
            get: { draft.keepAliveEnabled },
            set: { newValue in
                draft.keepAliveEnabled = newValue
                store.saveSettings(draft)
                DownloadManager.shared.refreshKeepAlive()
                TorrentManager.shared.refreshKeepAlive()
            }
        )
    }

    /// 检查更新：拉取 feed JSON 比对版本，发现新版给出安装入口。
    private func checkUpdate() async {
        store.saveSettings(draft)
        updateChecking = true
        updateState = nil
        updateInstallURL = nil
        defer { updateChecking = false }
        let feed = draft.updateFeedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: feed), url.scheme?.lowercased() == "https" else {
            updateState = "feed 地址须为 https（http 会被中间人替换成恶意安装包），已拒绝检查。"
            return
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                updateState = "检查失败：feed 返回 HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)。"
                return
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                updateState = "检查失败：feed 不是 JSON 对象。"
                return
            }
            let candidate = (root["latest"] as? [String: Any]) ?? root
            let rawVersion = (candidate["version"] as? String)
                ?? (candidate["tag_name"] as? String) ?? ""
            let version = rawVersion.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "^v", with: "", options: .regularExpression)
            guard !version.isEmpty else {
                updateState = "检查失败：feed 里没有 version/tag_name 字段。"
                return
            }
            var download = (candidate["url"] as? String)
                ?? (candidate["downloadUrl"] as? String)
                ?? (candidate["download_url"] as? String)
                ?? (candidate["ipaUrl"] as? String)
                ?? (candidate["ipa_url"] as? String)
            if download == nil, let assets = candidate["assets"] as? [[String: Any]] {
                download = assets.compactMap { $0["browser_download_url"] as? String }
                    .first { $0.lowercased().contains(".ipa") }
            }
            let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            if Self.isVersion(version, newerThan: current) {
                if let download, URL(string: download)?.scheme?.lowercased() == "https" {
                    updateInstallURL = download
                    updateState = "发现新版 \(version)（当前 \(current)），可点下方安装。"
                } else {
                    updateState = "发现新版 \(version)（当前 \(current)），但 feed 未提供 https IPA 下载地址，无法安装。"
                }
            } else {
                updateState = "已是最新版（当前 \(current)，feed \(version)）。"
            }
        } catch {
            updateState = "检查失败：\(error.localizedDescription)"
        }
    }

    private func installUpdate() {
        guard let download = updateInstallURL else { return }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = download.addingPercentEncoding(withAllowedCharacters: allowed) ?? download
        guard let url = URL(string: "livecontainer://install?url=\(encoded)") else {
            updateState = "安装链接构造失败。"
            return
        }
        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                Task { @MainActor in
                    updateState = "未能打开 LiveContainer 安装链接，请确认 host 已安装并手动导入 IPA。"
                }
            }
        }
    }

    /// 语义版本比较（1.10 > 1.9），非数字段按 0 处理。
    private static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        func parts(_ version: String) -> [Int] {
            version.split(separator: ".").map { Int(String($0.filter(\.isNumber))) ?? 0 }
        }
        let a = parts(lhs), b = parts(rhs)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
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
