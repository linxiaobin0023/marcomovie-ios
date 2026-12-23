import UIKit
import SwiftUI
import UniformTypeIdentifiers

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

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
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
                Button {
                    Task { await fetchPreview() }
                } label: {
                    HStack(spacing: 8) {
                        if isWorking { ProgressView().tint(MMDesign.onInk).mmDecorative() }
                        Text(isWorking ? "获取中…" : "获取预览")
                            .font(MMDesign.Typography.scaled(size: 16, weight: .semibold, relativeTo: .body))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundColor(MMDesign.onInk)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: MMDesign.Layout.primaryButtonHeight)
                    .background(MMDesign.ink, in: Capsule())
                    .contentShape(Capsule())
                    .opacity(isWorking || urlText.trimmingCharacters(in: .whitespaces).isEmpty ? 0.4 : 1)
                }
                .buttonStyle(MMPressStyle())
                .disabled(isWorking || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel(isWorking ? "正在获取插件预览" : "获取插件预览")
                .accessibilityValue(urlText.trimmingCharacters(in: .whitespaces).isEmpty ? "请先填写插件包 URL" : "")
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
        }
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
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                throw EngineError.network("HTTP \(http.statusCode)")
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
            let config = try HGPluginStore.install(pendingData)
            if let existing = store.sources.first(where: {
                $0.kind == .hgPlugin && $0.api == config.api
            }) {
                var updated = existing
                updated.name = config.name
                updated.enabled = true
                store.updateSource(updated)
                store.setCurrentSource(id: existing.id)
            } else {
                store.addSource(config)
                store.setCurrentSource(id: config.id)
            }
            preview = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 导入预览：能力与域名清单明示，用户确认后才安装。
private struct PluginPreviewView: View {
    let preview: HGPluginPreview
    let onInstall: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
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
