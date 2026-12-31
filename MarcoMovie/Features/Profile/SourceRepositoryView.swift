import UIKit
import SwiftUI

/// 源仓库：填 https 索引地址（index.json）→ 拉取列表 → 勾选批量导入。
/// 每个源逐个下载后走静态预览确认安装，绝不静默安装；
/// 已装源显示版本对比（可更新 / 已安装 / 已装更高版）。
struct SourceRepositoryView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var indexURLText = ""
    @State private var isLoading = false
    @State private var isImporting = false
    @State private var index: SourceIndex?
    @State private var selectedIDs: Set<String> = []
    @State private var errorMessage: String?
    @State private var resultLines: [String] = []

    /// 批量导入队列：逐个下载 → 静态预览确认 → 下一个，
    /// 取消当前个继续下一个，绝不静默安装。
    @State private var pendingQueue: [SourceIndexEntry] = []
    @State private var currentPreview: PendingPreview?
    @State private var currentHandled = false
    @State private var currentEntryName = ""
    /// 安装后递增，强制列表重读已装版本对比。
    @State private var refreshTick = 0

    private struct PendingPreview: Identifiable {
        let entry: SourceIndexEntry
        let data: Data
        let preview: HGPluginPreview
        var id: String { entry.id }
    }

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection(
                    title: "索引地址",
                    footer: "索引是 https 静态文件（index.json），里面列出源包地址。只接受 https；导入时每个源都会先静态预览、由你确认，不会静默安装。") {
                    MMLabeledFieldRow(label: "索引 URL",
                                      placeholder: "https://…/index.json",
                                      text: $indexURLText,
                                      keyboard: .URL,
                                      multiline: true)
                    MMFormDivider()
                    MMActionRow(title: "从剪贴板粘贴", systemImage: "doc.on.clipboard") {
                        if let pasted = UIPasteboard.general.string {
                            indexURLText = pasted.trimmingCharacters(
                                in: .whitespacesAndNewlines)
                        }
                    }
                }

                primaryButton(
                    title: isLoading ? "拉取中…" : "拉取源列表",
                    isWorking: isLoading,
                    disabled: isLoading || isImporting
                        || indexURLText.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty,
                    accessibilityLabel: isLoading ? "正在拉取源列表" : "拉取源列表"
                ) {
                    Task { await loadIndex() }
                }

                if let index {
                    entrySection(index)
                    if !index.warnings.isEmpty {
                        MMFormSection(title: "索引提示") {
                            ForEach(Array(index.warnings.enumerated()),
                                    id: \.offset) { offset, warning in
                                if offset > 0 { MMFormDivider() }
                                Text(warning)
                                    .font(MMDesign.Typography.scaled(
                                        size: 13.5, relativeTo: .subheadline))
                                    .foregroundColor(MMDesign.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .mmFormRow()
                                    .padding(.vertical, 6)
                            }
                        }
                    }
                    primaryButton(
                        title: isImporting
                            ? "导入中…"
                            : "导入所选（\(selectedIDs.count)）",
                        isWorking: isImporting,
                        disabled: isImporting || selectedIDs.isEmpty,
                        accessibilityLabel: "导入所选源，逐个预览确认"
                    ) {
                        Task { await startBatchImport(index) }
                    }
                }

                if !resultLines.isEmpty {
                    MMFormSection(title: "导入结果") {
                        ForEach(Array(resultLines.enumerated()),
                                id: \.offset) { offset, line in
                            if offset > 0 { MMFormDivider() }
                            Text(line)
                                .font(MMDesign.Typography.scaled(
                                    size: 13.5, relativeTo: .subheadline))
                                .fixedSize(horizontal: false, vertical: true)
                                .mmFormRow()
                                .padding(.vertical, 6)
                        }
                    }
                }
            }
            .mmReadableContentWidth(
                regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .navigationTitle("源仓库")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .sheet(item: $currentPreview, onDismiss: previewDismissed) { pending in
                PluginPreviewView(preview: pending.preview) {
                    installCurrent(pending)
                }
            }
            .alert("出错了", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    // MARK: - 列表

    @ViewBuilder
    private func entrySection(_ index: SourceIndex) -> some View {
        MMFormSection(
            title: "\(index.name)（\(index.entries.count) 个源）",
            footer: "勾选要导入的源。已装源会显示版本对比；可更新的导入后走覆盖安装，旧版保留可回滚。") {
            if index.entries.isEmpty {
                Text("索引里没有可用源（见下方提示）。")
                    .font(.subheadline)
                    .foregroundColor(MMDesign.textSecondary)
                    .mmFormRow()
                    .padding(.vertical, 6)
            }
            ForEach(Array(index.entries.enumerated()), id: \.element.id) { offset, entry in
                if offset > 0 { MMFormDivider() }
                entryRow(entry)
            }
        }
    }

    private func entryRow(_ entry: SourceIndexEntry) -> some View {
        _ = refreshTick
        let status = SourceIndexParser.updateStatus(
            entry: entry,
            installedVersion: HGPluginStore.installedVersion(id: entry.id))
        let selected = selectedIDs.contains(entry.id)
        return Button {
            if selected { selectedIDs.remove(entry.id) }
            else { selectedIDs.insert(entry.id) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(selected
                                     ? MMDesign.textPrimary
                                     : MMDesign.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if !entry.version.isEmpty {
                            badge("版本 \(entry.version)")
                        }
                        if let kind = entry.kindDisplayName {
                            badge(kind)
                        }
                        badge(status.displayText,
                              accent: status.isUpdateAvailable)
                    }
                    if !entry.description.isEmpty {
                        Text(entry.description)
                            .font(.caption)
                            .foregroundColor(MMDesign.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(entry.packageURL.host ?? "")
                        .font(.caption)
                        .foregroundColor(MMDesign.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MMRowPressStyle())
        .mmFormRow()
        .padding(.vertical, 8)
        .accessibilityLabel("\(entry.name)，\(status.displayText)")
        .accessibilityValue(selected ? "已勾选" : "未勾选")
        .accessibilityHint("点按勾选或取消")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func badge(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(accent ? MMDesign.textPrimary
                                    : MMDesign.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(MMDesign.bgSubtle)
            .clipShape(Capsule())
    }

    // MARK: - 拉取与批量导入

    private func loadIndex() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let (loaded, _) = try await SourceIndexParser.fetch(
                indexURLString: indexURLText)
            index = loaded
            // 默认勾选未安装与可更新的，已是最新版的不重复装。
            selectedIDs = Set(loaded.entries.filter { entry in
                switch SourceIndexParser.updateStatus(
                    entry: entry,
                    installedVersion: HGPluginStore.installedVersion(id: entry.id)) {
                case .notInstalled, .updateAvailable: return true
                case .upToDate, .installedNewer: return false
                }
            }.map(\.id))
            resultLines = []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func startBatchImport(_ index: SourceIndex) async {
        let chosen = index.entries.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        isImporting = true
        resultLines = []
        pendingQueue = chosen
        await advanceQueue()
    }

    private func downloadPackage(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(HTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            throw EngineError.network(
                PluginImportFetchPolicy.errorText(
                    statusCode: http.statusCode, body: data))
        }
        return data
    }

    /// 取队列下一个：下载 + 静态校验后弹预览；失败记结果并继续。
    private func advanceQueue() async {
        guard !pendingQueue.isEmpty else {
            isImporting = false
            currentPreview = nil
            refreshTick += 1
            return
        }
        let entry = pendingQueue.removeFirst()
        do {
            let data = try await downloadPackage(entry.packageURL)
            let preview = try HGPluginPackage.preview(data)
            currentHandled = false
            currentEntryName = entry.name
            currentPreview = PendingPreview(entry: entry,
                                            data: data,
                                            preview: preview)
            if preview.manifestId != entry.id {
                resultLines.append(
                    "提示：「\(entry.name)」包内 id 与索引 id 不一致，"
                    + "安装后版本对比按包内 id 为准。")
            }
        } catch {
            resultLines.append(
                "「\(entry.name)」下载/校验失败：\(error.localizedDescription)")
            await advanceQueue()
        }
    }

    private func installCurrent(_ pending: PendingPreview) {
        currentHandled = true
        do {
            // 批量导入不逐个抢当前源，装完由用户自己切换。
            try PluginInstallHelper.install(data: pending.data, store: store,
                                            setCurrent: false)
            resultLines.append("「\(pending.entry.name)」已安装（\(pending.preview.version)）。")
            selectedIDs.remove(pending.entry.id)
        } catch {
            resultLines.append("「\(pending.entry.name)」安装失败：\(error.localizedDescription)")
        }
        // 关闭预览后由 onDismiss 推进队列，避免 sheet 未关完就换下一个。
        currentPreview = nil
    }

    private func previewDismissed() {
        guard isImporting else { return }
        if !currentHandled {
            resultLines.append("「\(currentEntryName)」已跳过（预览时取消）。")
        }
        currentPreview = nil
        Task { await advanceQueue() }
    }

    private func primaryButton(title: String,
                               isWorking: Bool,
                               disabled: Bool,
                               accessibilityLabel: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isWorking {
                    ProgressView().tint(MMDesign.onInk).mmDecorative()
                }
                Text(title)
                    .font(MMDesign.Typography.scaled(
                        size: 16, weight: .semibold, relativeTo: .body))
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
            .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(MMPressStyle())
        .disabled(disabled)
        .accessibilityLabel(accessibilityLabel)
    }
}
