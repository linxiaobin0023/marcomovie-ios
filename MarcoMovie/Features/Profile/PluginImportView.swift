import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// 导入拉取失败文案：非 2xx 时解析错误正文的 message 展示，
/// 让用户看到源站拒绝原因（如 ticket 过期/需付费），而不是裸状态码。
/// 正文只取短消息并脱敏：不回显完整 URL、ticket 与长 token，不进日志。
enum PluginImportFetchPolicy {
    static func errorText(statusCode: Int, body: Data) -> String {
        if let points = pointsRequiredMessage(body) {
            return "HTTP \(statusCode)：\(points)"
        }
        guard let message = serverMessage(body) else {
            return "HTTP \(statusCode)"
        }
        return "HTTP \(statusCode)：\(message)"
    }

    /// 积分解锁类拒绝（402 POINTS_REQUIRED）：只报需消耗与余额，
    /// 不回显服务器原始 JSON；解锁须用户在源站自行确认，不代扣。
    static func pointsRequiredMessage(_ body: Data) -> String? {
        let slice = body.prefix(64 * 1024)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(slice)) as? [String: Any],
              (obj["code"] as? String) == "POINTS_REQUIRED" else { return nil }
        let cost = (obj["cost"] as? NSNumber)?.intValue
        let balance = (obj["balance"] as? NSNumber)?.intValue
        switch (cost, balance) {
        case let (cost?, balance?):
            return "需消耗 \(cost) 积分解锁，余额 \(balance) 积分。请先在源站解锁后再导入"
        case let (cost?, nil):
            return "需消耗 \(cost) 积分解锁。请先在源站解锁后再导入"
        default:
            return "需消耗积分解锁。请先在源站解锁后再导入"
        }
    }

    static func serverMessage(_ body: Data) -> String? {
        // 只看前 64KB，避免大正文拖慢/塞爆弹窗。
        let slice = body.prefix(64 * 1024)
        if let obj = try? JSONSerialization.jsonObject(with: Data(slice)) {
            if let raw = extractMessage(obj), let clean = sanitize(raw) {
                return clean
            }
            return nil
        }
        guard let text = String(data: Data(slice), encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // HTML 错误页不展示（标签噪声且可能含地址）。
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<") else { return nil }
        return sanitize(trimmed)
    }

    private static func extractMessage(_ obj: Any, depth: Int = 0) -> String? {
        guard depth < 3 else { return nil }
        if let dict = obj as? [String: Any] {
            for key in ["message", "msg", "error", "detail", "title", "reason"] {
                if let value = dict[key] as? String,
                   !value.trimmingCharacters(in: .whitespaces).isEmpty {
                    return value
                }
                if let nested = dict[key], let found = extractMessage(nested, depth: depth + 1) {
                    return found
                }
            }
            if let data = dict["data"], let found = extractMessage(data, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static let sanitizeRegexes: [NSRegularExpression] = [
        #"https?://\S+"#,
        #"(?i)\b(ticket|token|auth|key|secret|cookie)\s*[=:]\s*\S+"#,
        #"\b[A-Za-z0-9_\-\.]{32,}\b"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// 脱敏：剥 URL、ticket/token 等键值与长串，压空白，封顶 120 字。
    static func sanitize(_ raw: String) -> String? {
        var text = raw
        for regex in sanitizeRegexes {
            let ns = text as NSString
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: ns.length),
                withTemplate: "…")
        }
        text = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty, text != "…" else { return nil }
        return String(text.prefix(120))
    }
}

/// 插件导入/预览 sheet 底部布局（Blind Press 复按残留）：
/// 主按钮固定 safeAreaInset 底栏，栏高 = 上 10 + 按钮高 +
/// 下 12；滚动内容底部净空必须盖过整栏，脚注说明滚到
/// 底时整段停在底栏上方，不被按钮压住。底栏与禁用态
/// 按钮一律实色不透，脚注文字不得透过按钮露出。
enum PluginSheetLayout {
    static let bottomBarHeight: CGFloat =
        10 + MMDesign.Layout.primaryButtonHeight + 12
    static let contentBottomInset: CGFloat =
        MMDesign.Layout.sheetBottomInset + bottomBarHeight
}

/// 插件包（兼容格式）导入：拉取 → 静态预览（不执行插件代码）→ 确认安装。
/// 包本体只存本机，导入 URL（含可能的 ticket）不落盘、不进日志。
struct PluginImportView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var preview: HGPluginPreview?
    @State private var pendingData: Data?
    @State private var isScanning = false
    @State private var isPickingFile = false
    @State private var noticeMessage: String?
    /// 插件入口识别到订阅配置时先暂存待确认，确认前不落店
    /// （此前直接 apply 污写，用户点的是获取预览不是导入订阅）。
    @State private var pendingSubscription: (parsed: ParsedSubscription, urlString: String)?

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: PluginSheetLayout.contentBottomInset) {
                MMFormSection(title: "插件包地址",
                              footer: "支持插件包（兼容格式，JSON / gzip）。获取预览只做静态校验，不执行插件代码；确认安装后插件在沙箱中运行，只能访问其声明的域名。") {
                    MMLabeledFieldRow(label: "插件包 URL",
                                      placeholder: "https://…/source.json",
                                      text: $urlText,
                                      keyboard: .URL,
                                      multiline: true)
                    MMFormDivider()
                    MMActionRow(title: "从剪贴板粘贴", systemImage: "doc.on.clipboard") {
                        pasteFromClipboard()
                    }
                    MMFormDivider()
                    MMActionRow(title: "从本地文件导入", systemImage: "folder") {
                        isPickingFile = true
                    }
                    MMFormDivider()
                    MMActionRow(title: "扫码导入", systemImage: "qrcode.viewfinder") {
                        isScanning = true
                    }
                }
            }
            // 主按钮固定底栏：半屏 sheet 下滚动内容里的按钮会
            // 被底边裁切、点中心落到 sheet 外误关（Blind Press
            // 2027-01-01）。safeAreaInset 保证整钮恒在 sheet 内，
            // 键盘弹起时随之上移。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                fetchPreviewButton
                    .padding(.horizontal, MMDesign.Space.page)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                    .frame(maxWidth: MMDesign.Layout.formContentMaxWidth)
                    .frame(maxWidth: .infinity)
                    // 实色底栏：半透时滚动脚注会透过底栏/按钮
                    // 露出与按钮文字重叠（Blind Press 复按残留）。
                    .background(MMDesign.bgCanvas)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(MMDesign.hairline)
                            .frame(height: 0.75)
                    }
            }
            .navigationTitle("导入插件包")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $isScanning) {
                QRScannerView { text in urlText = text }
            }
            .fileImporter(isPresented: $isPickingFile,
                          allowedContentTypes: [.json, .gzip, .data],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    loadLocalPackage(url)
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .sheet(item: $preview) { preview in
                PluginPreviewView(preview: preview) {
                    install()
                }
            }
            .onAppear {
                // 打开导入页时顺带做到期检查；只生成待确认新版，
                // 不静默安装，确认入口在对应插件源中心。
                for source in store.sources where source.kind == .hgPlugin {
                    HGPluginUpdateManager.shared.scheduleCheckIfDue(config: source)
                }
                autoImportForScreenshotIfNeeded()
            }
            .alert("导入失败", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .alert("识别为订阅配置", isPresented: Binding(
                get: { pendingSubscription != nil },
                set: { if !$0 { pendingSubscription = nil } })) {
                Button("取消", role: .cancel) { pendingSubscription = nil }
                Button("导入订阅") {
                    guard let pending = pendingSubscription else { return }
                    pendingSubscription = nil
                    noticeMessage = "已导入订阅："
                        + SubscriptionApplyHelper.apply(
                            parsed: pending.parsed,
                            urlString: pending.urlString, store: store)
                }
            } message: {
                Text("该链接是订阅配置（\(pendingSubscription?.parsed.sites.count ?? 0) 个源），不是插件包。确认后才会导入。")
            }
            .alert("导入完成", isPresented: Binding(
                get: { noticeMessage != nil },
                set: { if !$0 { noticeMessage = nil } })) {
                Button("好") { noticeMessage = nil; dismiss() }
            } message: {
                Text(noticeMessage ?? "")
            }
        }
    }

    private var fetchPreviewButton: some View {
        // 空 URL 禁用态用实色灰底+次级字，不整钮降透明度：
        // 旧 opacity 0.4 让按钮下方滚动脚注透过胶囊露出、
        // 与「获取预览」重叠（Blind Press 复按残留）。
        let isEmptyURL = urlText
            .trimmingCharacters(in: .whitespaces).isEmpty
        let isDisabledLook = isEmptyURL && !isWorking
        return Button {
            Task { await fetchPreview() }
        } label: {
            HStack(spacing: 8) {
                if isWorking { ProgressView().tint(MMDesign.onInk).mmDecorative() }
                Text(isWorking ? "获取中…" : "获取预览")
                    .font(MMDesign.Typography.scaled(size: 16, weight: .semibold, relativeTo: .body))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundColor(isDisabledLook
                             ? MMDesign.textSecondary : MMDesign.onInk)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .frame(minHeight: MMDesign.Layout.primaryButtonHeight)
            .background(isDisabledLook
                        ? MMDesign.bgPressed : MMDesign.ink,
                        in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(MMPressStyle())
        .disabled(isWorking || isEmptyURL)
        .accessibilityLabel(isWorking ? "正在获取插件预览" : "获取插件预览")
        .accessibilityValue(urlText.trimmingCharacters(in: .whitespaces).isEmpty ? "请先填写插件包 URL" : "")
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    /// 截图验证（无 GUI 点击自动化）：-MMHGImportAutoLocal 用本机已存包文件
    /// 走 loadLocalPackage 同一路径进预览；再加 -MMHGImportAutoInstall
    /// 预览出现后自动确认安装。正常启动无此参数完全不动作。
    private func autoImportForScreenshotIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-MMHGImportAutoLocal") else { return }
        let dir = HGPluginStore.directory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        guard let pkg = files.first(where: {
            $0.lastPathComponent.hasSuffix(".pkg.json")
                && !$0.lastPathComponent.contains("synthetic")
        }) else { return }
        loadLocalPackage(pkg)
        if args.contains("-MMHGImportAutoInstall") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { install() }
        }
    }

    /// 剪贴板：插件包 JSON 直接进静态预览；URL 填入地址框。
    private func pasteFromClipboard() {
        guard let pasted = UIPasteboard.general.string else { return }
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{") {
            do {
                let data = Data(text.utf8)
                preview = try HGPluginPackage.preview(data)
                pendingData = data
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            urlText = text
        }
    }

    /// 本地文件（.json/.gz 包）：读入后静态预览，确认才安装。
    private func loadLocalPackage(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            preview = try HGPluginPackage.preview(data)
            pendingData = data
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func fetchPreview() async {
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            errorMessage = "地址不合法"
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            // 与 App 统一请求口径对齐（okhttp UA），不伪装第三方本体；
            // 默认 CFNetwork UA 易被源站按非生态客户端拒绝（403/402）。
            request.setValue(HTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            // 有界下载：插件包/订阅配置超上限立即中止，防大流读满内存。
            let (data, statusCode) = try await BoundedHTTPDownloader.download(
                request: request,
                maxBytes: SourceIndexParser.maxPackageBytes,
                requestTimeout: 30, resourceTimeout: 60) { _, newRequest in
                newRequest
            }
            if !(200...299).contains(statusCode) {
                throw EngineError.network(
                    PluginImportFetchPolicy.errorText(statusCode: statusCode, body: data))
            }
            // 入口选错自动识别：TVBox sites 配置转订阅导入，不让用户重贴。
            if ImportPayloadDetector.detect(data) == .subscription {
                let text = String(decoding: data, as: UTF8.self)
                let sourceURL = url.absoluteString
                let existing = store.subscriptions.first { $0.url == sourceURL }
                let parsed = try SubscriptionParser.parse(
                    text: text, baseURL: url,
                    subscriptionId: existing?.id ?? UUID())
                pendingSubscription = (parsed, sourceURL)
                return
            }
            // 静态预览：只解析 manifest，不执行 code、不落盘。
            preview = try HGPluginPackage.preview(data)
            pendingData = data
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func install() {
        guard let pendingData else { return }
        do {
            try PluginInstallHelper.install(data: pendingData, store: store)
            preview = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 导入预览：能力与域名清单明示，用户确认后才安装。
/// 插件包安装落店（导入页与订阅入口自动识别共用，避免两套逻辑漂移）。
enum PluginInstallHelper {
    /// setCurrent=false 供批量导入：逐个装不抢当前源，装完用户自选。
    static func install(data: Data, store: AppStore,
                        setCurrent: Bool = true) throws {
        let config = try HGPluginStore.install(data)
        if let existing = store.sources.first(where: {
            $0.kind == .hgPlugin && $0.api == config.api
        }) {
            var updated = existing
            updated.name = config.name
            updated.enabled = true
            store.updateSource(updated)
            if setCurrent { store.setCurrentSource(id: existing.id) }
        } else {
            store.addSource(config)
            if setCurrent { store.setCurrentSource(id: config.id) }
        }
    }
}

struct PluginPreviewView: View {
    let preview: HGPluginPreview
    let onInstall: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: PluginSheetLayout.contentBottomInset) {
                MMFormSection(title: "插件") {
                    row("名称", preview.name)
                    MMFormDivider()
                    row("版本", preview.version.isEmpty ? "—" : preview.version
                        + (preview.installedVersion.map { "（已安装 \($0)，将覆盖）" } ?? ""))
                    if !preview.author.isEmpty {
                        MMFormDivider()
                        row("作者", preview.author)
                    }
                    if !preview.description.isEmpty {
                        MMFormDivider()
                        Text(preview.description)
                            .font(MMDesign.Typography.scaled(size: 13.5, relativeTo: .subheadline))
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundColor(MMDesign.textSecondary)
                            .mmFormRow()
                            .padding(.vertical, 6)
                    }
                }
                MMFormSection(title: "更新与回滚",
                              footer: "覆盖安装会把当前版保留为可恢复版本，插件 storage、账号状态、收藏和历史不删除。自动检查只下载并静态校验新版，确认后才安装。") {
                    row("更新地址", preview.updateAddressState.displayText)
                    if let installed = preview.installedVersion {
                        MMFormDivider()
                        row("版本关系", versionRelation(installed: installed))
                    }
                }
                MMFormSection(title: "能力与权限",
                              footer: "插件在隔离沙箱运行：只能调用宿主提供的请求/存储/加密原语，网络仅限下方声明域名，存储按源隔离。预览阶段未执行任何插件代码。") {
                    row("能力", preview.capabilities.isEmpty
                        ? "—" : preview.capabilities.joined(separator: "、"))
                    if !preview.channels.isEmpty {
                        MMFormDivider()
                        row("频道", preview.channels.map(\.label).joined(separator: "、"))
                    }
                    MMFormDivider()
                    row("接口域名", "\(preview.origins.count) 个")
                    MMFormDivider()
                    row("媒体域名", "\(preview.mediaOrigins.count) 个")
                    MMFormDivider()
                    row("封面解密", preview.hasImageDecrypt ? "AES-128-CBC（宿主处理）" : "无")
                    MMFormDivider()
                    row("代码大小", "\(preview.codeBytes / 1024) KB")
                }
            }
            // 同导入页：确认钮固定底栏，半屏 sheet 不裁切。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    onInstall()
                } label: {
                    Text(preview.installedVersion == nil ? "确认安装" : "覆盖安装")
                        .font(MMDesign.Typography.scaled(size: 16, weight: .semibold, relativeTo: .body))
                        .foregroundColor(MMDesign.onInk)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: MMDesign.Layout.primaryButtonHeight)
                        .background(MMDesign.ink, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .frame(maxWidth: MMDesign.Layout.formContentMaxWidth)
                .frame(maxWidth: .infinity)
                .background(MMDesign.bgCanvas)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(MMDesign.hairline)
                        .frame(height: 0.75)
                }
            }
            .navigationTitle("导入预览")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func versionRelation(installed: String) -> String {
        switch HGPluginVersion.compare(preview.version, installed) {
        case .orderedDescending: return "高于已安装 \(installed)，属于升级"
        case .orderedSame: return "与已安装 \(installed) 同版"
        case .orderedAscending: return "低于已安装 \(installed)，属于手动降级"
        }
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private func row(_ title: String, _ value: String) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(MMDesign.Typography.scaled(size: 15, weight: .semibold, relativeTo: .subheadline))
                    Text(value)
                        .foregroundColor(MMDesign.textSecondary)
                }
            } else {
                HStack(spacing: 12) {
                    Text(title)
                    Spacer(minLength: 12)
                    Text(value)
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .mmFormRow()
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}
