import UIKit
import SwiftUI

/// 源管理：订阅导入/刷新/删除 + 源列表（切换当前源）/ 手动添加 / 编辑 / 删除。
struct SourceListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var editingSource: SourceConfig? = nil
    @State private var isAdding = false
    @State private var isImporting = false
    @State private var isImportingPlugin = false
    @State private var isConvertingInterface = false
    @State private var isBrowsingRepository = false
    @State private var convertingSource: SourceConfig? = nil
    @State private var refreshingIds: Set<UUID> = []
    @State private var errorMessage: String? = nil
    @State private var noticeMessage: String? = nil
    @State private var pendingSubscriptionDeletion: SubscriptionRecord? = nil
    @State private var pendingSourceDeletion: SourceConfig? = nil
    @State private var showConfigCenter = false
    @ObservedObject private var cspConversion = CspConversionCenter.shared

    var body: some View {
        Group {
            if store.sources.isEmpty && store.subscriptions.isEmpty {
                EmptyStateView(title: "还没有内容源",
                                      message: "导入订阅配置，或点右上角 + 手动添加。\n缤果TV 不内置任何内容源。",
                                      systemImage: "antenna.radiowaves.left.and.right",
                                      actionTitle: "导入订阅") {
                    isImporting = true
                }
                .padding(.bottom, MMDesign.Layout.pageBottomInset)
            } else {
                MMFormPage {
                    if cspConversion.isConverting {
                        MMFormSection {
                            HStack(spacing: 12) {
                                ProgressView()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("CSP 引擎准备中…")
                                        .font(.subheadline.weight(.medium))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text("首次导入需转换插件（约 1–3 分钟），后台进行，不影响其他源使用。")
                                        .font(.caption)
                                        .foregroundColor(MMDesign.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .mmFormRow()
                            .padding(.vertical, 6)
                        }
                    }
                    if !store.subscriptions.isEmpty {
                        let countsBySub = Dictionary(grouping: store.sources.compactMap(\.subscriptionId), by: { $0 })
                            .mapValues(\.count)
                        MMFormSection(title: "订阅") {
                            ForEach(Array(store.subscriptions.enumerated()), id: \.element.id) { index, subscription in
                                if index > 0 { MMFormDivider() }
                                subscriptionRow(subscription, sourceCount: countsBySub[subscription.id] ?? 0)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("内容源（\(store.sources.count)）")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(MMDesign.textSecondary)
                            .padding(.leading, 4)
                        // 百源列表改 LazyVStack 分块渲染，避免进源管理页一次性构建 100–300 个带 Menu/contextMenu 的行导致主线程掉帧。
                        LazyVStack(spacing: 0) {
                            ForEach(Array(store.sources.enumerated()), id: \.element.id) { index, source in
                                if index > 0 { MMFormDivider() }
                                sourceRow(source)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
                        .background(
                            RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous)
                                .fill(MMDesign.bgCard)
                                .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 5)
                        )
                    }
                }
            }
        }
        .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .navigationTitle("源管理")
        .mmNavigationBar()
        .mmHideTabBar()
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        isImporting = true
                    } label: {
                        Label("导入订阅", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        isImportingPlugin = true
                    } label: {
                        Label("导入插件包", systemImage: "puzzlepiece.extension")
                    }
                    Button {
                        isConvertingInterface = true
                    } label: {
                        Label("转换接口为插件源", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        isBrowsingRepository = true
                    } label: {
                        Label("源仓库", systemImage: "shippingbox")
                    }
                    Button {
                        isAdding = true
                    } label: {
                        Label("手动添加源", systemImage: "plus")
                    }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("添加源")
                .accessibilityHint("导入订阅、导入插件包、转换接口为插件源、源仓库或手动添加源")
            }
        }
        .sheet(isPresented: $isAdding) {
            SourceEditView(source: nil)
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isImporting) {
            SubscriptionImportView()
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isImportingPlugin) {
            PluginImportView()
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $editingSource) { source in
            SourceEditView(source: source)
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isConvertingInterface) {
            InterfaceConvertView(source: nil)
                .environmentObject(store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $convertingSource) { source in
            InterfaceConvertView(source: source)
                .environmentObject(store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isBrowsingRepository) {
            SourceRepositoryView()
                .environmentObject(store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showConfigCenter) {
            NavigationStack { CloudHomeView() }
                .environmentObject(store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .alert("出错了", isPresented: errorBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("完成", isPresented: noticeBinding) {
            Button("好", role: .cancel) { noticeMessage = nil }
        } message: {
            Text(noticeMessage ?? "")
        }
        .confirmationDialog("删除订阅？",
                            isPresented: subscriptionDeletionBinding,
                            titleVisibility: .visible,
                            presenting: pendingSubscriptionDeletion) { subscription in
            Button("删除订阅", role: .destructive) {
                store.deleteSubscription(id: subscription.id)
                pendingSubscriptionDeletion = nil
            }
            Button("取消", role: .cancel) { pendingSubscriptionDeletion = nil }
        } message: { subscription in
            Text(SourceDeletionPrompt.subscriptionMessage(
                name: subscription.name,
                sourceCount: store.sources(ofSubscription: subscription.id).count,
                liveCount: store.liveSources.filter { $0.subscriptionId == subscription.id }.count,
                includesCurrentSource: store.currentSource?.subscriptionId == subscription.id))
        }
        .confirmationDialog("删除源？",
                            isPresented: sourceDeletionBinding,
                            titleVisibility: .visible,
                            presenting: pendingSourceDeletion) { source in
            Button("删除源", role: .destructive) {
                store.deleteSource(id: source.id)
                pendingSourceDeletion = nil
            }
            Button("取消", role: .cancel) { pendingSourceDeletion = nil }
        } message: { source in
            Text(SourceDeletionPrompt.sourceMessage(
                name: source.name,
                isCurrentSource: store.currentSource?.id == source.id))
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private var subscriptionDeletionBinding: Binding<Bool> {
        Binding(get: { pendingSubscriptionDeletion != nil },
                set: { if !$0 { pendingSubscriptionDeletion = nil } })
    }

    private var sourceDeletionBinding: Binding<Bool> {
        Binding(get: { pendingSourceDeletion != nil },
                set: { if !$0 { pendingSourceDeletion = nil } })
    }

    private var noticeBinding: Binding<Bool> {
        Binding(get: { noticeMessage != nil },
                set: { if !$0 { noticeMessage = nil } })
    }

    // MARK: - 订阅行

    private func subscriptionRow(_ subscription: SubscriptionRecord, sourceCount count: Int) -> some View {
        let isRefreshing = refreshingIds.contains(subscription.id)
        return HStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.title3)
                .frame(width: 28)
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                Text(subscription.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(count) 个源 · 更新于 \(Self.dateText(subscription.updatedAt))")
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(SensitiveDataRedactor.displayHost(for: subscription.url))
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer()
            if isRefreshing {
                ProgressView()
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("正在刷新订阅 \(subscription.name)")
            } else {
                Button {
                    Task { await refresh(subscription) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MMPressStyle(scale: 0.92))
                .accessibilityLabel("刷新订阅 \(subscription.name)")
            }
            Menu {
                Button(role: .destructive) {
                    pendingSubscriptionDeletion = subscription
                } label: { Label("删除订阅", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.callout.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("订阅 \(subscription.name) 的更多操作")
            .accessibilityHint("包含删除订阅")
        }
        .mmFormRow()
        .padding(.vertical, 8)
        .contextMenu {
            Button {
                Task { await refresh(subscription) }
            } label: {
                Label("刷新订阅", systemImage: "arrow.clockwise")
            }
            Button(role: .destructive) {
                pendingSubscriptionDeletion = subscription
            } label: {
                Label("删除订阅", systemImage: "trash")
            }
        }
    }

    private func refresh(_ subscription: SubscriptionRecord) async {
        guard !refreshingIds.contains(subscription.id) else { return }
        refreshingIds.insert(subscription.id)
        defer { refreshingIds.remove(subscription.id) }
        do {
            let parsed = try await SubscriptionImporter.fetch(urlString: subscription.url,
                                                              subscriptionId: subscription.id)
            var record = subscription
            record.spiderJar = parsed.spiderJar
            record.siteCount = parsed.sites.count
            record.updatedAt = Date()
            store.applySubscription(record, parsed: parsed)
            // CSP jar 后台预转换（首次约 161 秒），进度在源管理页横幅展示。
            CspEngine.prewarm(sources: parsed.sites)
            noticeMessage = "订阅「\(subscription.name)」已刷新，共 \(parsed.sites.count) 个源。"
                + parsed.noticeSuffix
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private static func dateText(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }

    // MARK: - 源行

    private func sourceRow(_ source: SourceConfig) -> some View {
        let isCurrent = store.currentSource?.id == source.id
        let selectable = source.enabled && source.isEngineReady
        return HStack(spacing: 4) {
            Button {
                if !source.enabled {
                    noticeMessage = "「\(source.name)」已停用，请在编辑中启用后再设为当前源。"
                } else if !source.isEngineReady {
                    noticeMessage = "「\(source.name)」引擎待接入，暂不可设为当前源。"
                } else {
                    store.setCurrentSource(source)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .frame(width: 28)
                        .foregroundColor(isCurrent ? MMDesign.textPrimary : MMDesign.textSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Theme.spacingXS) {
                        Text(source.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(selectable ? MMDesign.textPrimary : MMDesign.textSecondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: Theme.spacingS) {
                            badge(source.kind.displayName)
                            if ConfigCenterPolicy.isConfigCenter(source) {
                                badge("网盘配置", accent: true)
                            }
                            if !source.isEngineReady {
                                badge("引擎待接入", accent: true)
                            }
                            if !source.enabled {
                                badge("已停用", accent: true)
                            }
                        }
                        Text(SensitiveDataRedactor.displayHost(for: source.api))
                            .font(.caption)
                            .foregroundColor(MMDesign.textSecondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(MMRowPressStyle())
            .accessibilityLabel(sourceAccessibilityLabel(source, isCurrent: isCurrent))
            .accessibilityHint(selectable ? "设为当前内容源" : "该源不可用，点按查看原因")
            .accessibilityAddTraits(isCurrent ? [.isSelected] : [])

            Menu {
                if !isCurrent && selectable {
                    Button { store.setCurrentSource(source) } label: {
                        Label("设为当前", systemImage: "checkmark.circle")
                    }
                }
                if ConfigCenterPolicy.isConfigCenter(source) {
                    Button { showConfigCenter = true } label: {
                        Label("打开网盘配置", systemImage: "cloud")
                    }
                }
                if source.kind == .httpCms {
                    Button { convertingSource = source } label: {
                        Label("转换为插件源", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                Button { editingSource = source } label: {
                    Label("编辑", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    pendingSourceDeletion = source
                } label: { Label("删除", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.callout.weight(.semibold))
                    .foregroundColor(MMDesign.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("源 \(source.name) 的更多操作")
            .accessibilityHint(source.kind == .httpCms
                               ? "包含转换为插件源、编辑和删除" : "包含编辑和删除")
        }
        .mmFormRow()
        .padding(.vertical, 8)
        .contextMenu {
            if selectable && !isCurrent {
                Button {
                    store.setCurrentSource(source)
                } label: {
                    Label("设为当前", systemImage: "checkmark.circle")
                }
            }
            if ConfigCenterPolicy.isConfigCenter(source) {
                Button {
                    showConfigCenter = true
                } label: {
                    Label("打开网盘配置", systemImage: "cloud")
                }
            }
            if source.kind == .httpCms {
                Button {
                    convertingSource = source
                } label: {
                    Label("转换为插件源", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            Button {
                editingSource = source
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            Button(role: .destructive) {
                pendingSourceDeletion = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func sourceAccessibilityLabel(_ source: SourceConfig, isCurrent: Bool) -> String {
        var parts = [source.name, source.kind.displayName]
        if isCurrent { parts.append("当前源") }
        if !source.isEngineReady { parts.append("引擎待接入") }
        if !source.enabled { parts.append("已停用") }
        return parts.joined(separator: "，")
    }

    private func badge(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(accent ? MMDesign.textPrimary : MMDesign.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(MMDesign.bgSubtle)
            .clipShape(Capsule())
    }
}

/// 删除确认文案（纯逻辑供单测）：明示影响面与保留项，取消时不执行任何删除。
enum SourceDeletionPrompt {
    static func subscriptionMessage(name: String, sourceCount: Int, liveCount: Int,
                                    includesCurrentSource: Bool) -> String {
        var message = "将删除订阅「\(name)」带来的 \(sourceCount) 个源和 \(liveCount) 组直播。"
            + "收藏和观看历史会保留。删除后无法恢复，重新导入需要原订阅地址。"
        if includesCurrentSource {
            message += "其中包含当前源，删除后会自动重新选择当前源。"
        }
        return message
    }

    static func sourceMessage(name: String, isCurrentSource: Bool) -> String {
        var message = "将删除源「\(name)」。"
            + "收藏和观看历史会保留，但这个源的条目之后可能无法打开。删除后无法恢复。"
        if isCurrentSource {
            message += "这是当前源，删除后会自动重新选择当前源。"
        }
        return message
    }
}

// MARK: - 订阅导入

/// 订阅解析结果落店（订阅入口与插件入口自动识别共用）。
enum SubscriptionApplyHelper {
    @discardableResult
    static func apply(parsed: ParsedSubscription, urlString: String,
                      store: AppStore) -> String {
        let existing = store.subscriptions.first { $0.url == urlString }
        let host = URL(string: urlString)?.host ?? "订阅"
        let record = SubscriptionRecord(
            id: existing?.id ?? parsed.sites.first?.subscriptionId ?? UUID(),
            url: urlString,
            name: existing?.name ?? host,
            spiderJar: parsed.spiderJar,
            siteCount: parsed.sites.count,
            updatedAt: Date(),
            createdAt: existing?.createdAt ?? Date()
        )
        store.applySubscription(record, parsed: parsed)
        CspEngine.prewarm(sources: parsed.sites)
        let ready = parsed.sites.filter { $0.isEngineReady }.count
        let pending = parsed.sites.count - ready
        AppLogger.shared.log("SUB", "导入完成 host=\(host) sites=\(parsed.sites.count) ready=\(ready)")
        return "共 \(parsed.sites.count) 个源，可用 \(ready) 个"
            + (pending > 0 ? "，引擎待接入 \(pending) 个（Python/CSP 等）。" : "。")
            + parsed.noticeSuffix
    }
}

/// 粘贴订阅 URL 导入 TVBox/CatVod 风格配置；同 URL 已存在则刷新该订阅。
struct SubscriptionImportView: View {
    var initialURL: String = ""
    var onImported: (() -> Void)? = nil
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var isWorking = false
    @State private var errorMessage: String? = nil
    @State private var resultMessage: String? = nil
    @State private var isScanning = false
    @State private var pluginPreview: HGPluginPreview? = nil
    @State private var pendingPluginData: Data? = nil

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection(title: "订阅地址",
                              footer: "支持 TVBox / CatVod 风格 JSON 配置；插件包链接也会自动识别并转预览安装。CSP 源首次导入会在后台转换插件（约 1–3 分钟），其余源可直接使用。") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("订阅链接")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(MMDesign.textSecondary)
                        TextField("https://…/config.json", text: $urlText, axis: .vertical)
                            .font(.subheadline)
                            .foregroundColor(MMDesign.textPrimary)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                            .lineLimit(1...4)
                            .frame(minHeight: 44)
                            .accessibilityLabel("订阅链接")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    MMFormDivider()
                    MMActionRow(title: "从剪贴板粘贴", systemImage: "doc.on.clipboard") {
                        if let pasted = UIPasteboard.general.string {
                            urlText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    MMFormDivider()
                    MMActionRow(title: "扫码导入", systemImage: "qrcode.viewfinder") {
                        isScanning = true
                    }
                }
                Button {
                    Task { await importSubscription() }
                } label: {
                    HStack(spacing: 8) {
                        if isWorking { ProgressView().tint(MMDesign.onInk) }
                        Text(isWorking ? "导入中…" : "导入")
                            .font(.callout.weight(.semibold))
                    }
                    .foregroundColor(MMDesign.onInk)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .frame(minHeight: 54)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                    .opacity(isWorking || urlText.trimmingCharacters(in: .whitespaces).isEmpty ? 0.4 : 1)
                }
                .buttonStyle(MMPressStyle())
                .disabled(isWorking || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                if let resultMessage {
                    MMFormSection(title: "结果") {
                        Text(resultMessage)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .mmFormRow()
                            .padding(.vertical, 6)
                    }
                }
            }
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .onAppear { if urlText.isEmpty { urlText = initialURL } }
            .navigationTitle("导入订阅")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $isScanning) {
                QRScannerView { text in urlText = text }
            }
            .sheet(item: $pluginPreview) { preview in
                PluginPreviewView(preview: preview) { installPlugin() }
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

    private func installPlugin() {
        guard let pendingPluginData else { return }
        do {
            try PluginInstallHelper.install(data: pendingPluginData, store: store)
            pluginPreview = nil
            resultMessage = "已识别为插件包并安装完成。"
            onImported?()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importSubscription() async {
        let urlString = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        isWorking = true
        defer { isWorking = false }
        do {
            // 单次下载后按内容识别：插件包转静态预览确认安装，
            // 不重复请求（带 ticket 链接重复下载可能再次扣费/失效）。
            let (data, url) = try await SubscriptionImporter.fetchPayload(urlString: urlString)
            if ImportPayloadDetector.detect(data) == .pluginPackage {
                pluginPreview = try HGPluginPackage.preview(data)
                pendingPluginData = data
                resultMessage = "已识别为插件包，请在预览中确认安装。"
                return
            }
            let existing = store.subscriptions.first { $0.url == urlString }
            let parsed = try SubscriptionParser.parse(
                text: String(decoding: data, as: UTF8.self), baseURL: url,
                subscriptionId: existing?.id ?? UUID())
            resultMessage = "导入成功："
                + SubscriptionApplyHelper.apply(
                    parsed: parsed, urlString: urlString, store: store)
            onImported?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 添加 / 编辑源表单

/// source 为 nil 表示添加，否则编辑。表单含名称 / 类型 / API / ext / jar / 启用。
private struct SourceEditView: View {
    let source: SourceConfig?

    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind: SourceKind = .httpCms
    @State private var api = ""
    @State private var ext = ""
    @State private var jar = ""
    @State private var enabled = true

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty &&
        !api.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection(title: "基本") {
                    MMLabeledFieldRow(label: "名称", placeholder: "输入源名称", text: $name)
                    MMFormDivider()
                    Menu {
                        ForEach(SourceKind.allCases.filter { $0 != .hgPlugin || kind == .hgPlugin }, id: \.self) { option in
                            Button(option.displayName) { kind = option }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Text("类型")
                            Spacer()
                            Text(kind.displayName)
                                .foregroundColor(MMDesign.textSecondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(MMDesign.textTertiary)
                                .accessibilityHidden(true)
                        }
                        .mmFormRow()
                    }
                    .accessibilityLabel("源类型")
                    .accessibilityValue(kind.displayName)
                    .accessibilityHint("选择内容源类型")
                }
                MMFormSection(title: "接口") {
                    MMLabeledFieldRow(label: "API 地址", placeholder: "https://…", text: $api, keyboard: .URL)
                    MMFormDivider()
                    MMLabeledFieldRow(label: "ext（扩展参数，可空）", placeholder: "输入扩展参数", text: $ext)
                    MMFormDivider()
                    MMLabeledFieldRow(label: "jar 地址（CSP 源，可空）", placeholder: "https://…", text: $jar, keyboard: .URL)
                }
                MMFormSection {
                    MMToggleRow(title: "启用", isOn: $enabled)
                }
            }
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .navigationTitle(source == nil ? "添加源" : "编辑源")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") { save() }
                        .disabled(!isValid)
                }
            }
            .onAppear {
                if let source = source {
                    name = source.name
                    kind = source.kind
                    api = source.api
                    ext = source.ext ?? ""
                    jar = source.jar ?? ""
                    enabled = source.enabled
                }
            }
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedAPI = api.trimmingCharacters(in: .whitespaces)
        let trimmedExt = ext.trimmingCharacters(in: .whitespaces)
        let trimmedJar = jar.trimmingCharacters(in: .whitespaces)
        if let existing = source {
            var updated = existing
            updated.name = trimmedName
            updated.kind = kind
            updated.api = trimmedAPI
            updated.ext = trimmedExt.isEmpty ? nil : trimmedExt
            updated.jar = trimmedJar.isEmpty ? nil : trimmedJar
            updated.enabled = enabled
            if kind != existing.kind || trimmedAPI != existing.api {
                updated.enginePending = nil
            }
            store.updateSource(updated)
        } else {
            store.addSource(SourceConfig(name: trimmedName,
                                         kind: kind,
                                         api: trimmedAPI,
                                         ext: trimmedExt.isEmpty ? nil : trimmedExt,
                                         jar: trimmedJar.isEmpty ? nil : trimmedJar,
                                         enabled: enabled))
        }
        dismiss()
    }
}

// MARK: - 接口转换

/// 标准接口探测后在本机生成插件包：静态预览确认才安装，原源保留不变。
private struct InterfaceConvertView: View {
    let source: SourceConfig?

    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var name = ""
    @State private var api = ""
    @State private var isWorking = false
    @State private var conversion: MacCMSPluginConversion?
    @State private var installedSourceId: UUID?
    @State private var errorMessage: String?

    private var canProbe: Bool {
        !isWorking && !api.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection(
                    title: "接口",
                    footer: "先探测分类、列表、搜索和详情结构，符合标准形态才生成插件包。生成包只保存在本机，原源不会被替换或删除，可切换对比。") {
                    MMLabeledFieldRow(label: "名称",
                                      placeholder: "输入插件源名称（可空）",
                                      text: $name)
                    MMFormDivider()
                    MMLabeledFieldRow(label: "接口地址",
                                      placeholder: "https://…",
                                      text: $api,
                                      keyboard: .URL,
                                      multiline: true)
                }

                primaryButton(
                    title: isWorking ? "探测中…" : "探测并生成预览",
                    isWorking: isWorking,
                    disabled: !canProbe,
                    accessibilityLabel: isWorking ? "正在探测接口" : "探测接口并生成插件预览"
                ) {
                    Task { await probe() }
                }

                if let conversion {
                    previewSection(conversion)
                    if let installedSourceId {
                        MMFormSection(title: "安装完成",
                                      footer: "插件源已与原源并存，当前源未自动切换。") {
                            MMActionRow(title: "设为当前插件源",
                                        systemImage: "checkmark.circle",
                                        accessibilityHint: "切换到刚安装的插件源，原源仍保留") {
                                store.setCurrentSource(id: installedSourceId)
                                dismiss()
                            }
                            MMFormDivider()
                            MMActionRow(title: "完成",
                                        systemImage: "checkmark",
                                        accessibilityHint: "关闭转换页，不切换当前源") {
                                dismiss()
                            }
                        }
                    } else {
                        primaryButton(
                            title: conversion.preview.installedVersion == nil
                                ? "确认安装插件源" : "覆盖安装插件源",
                            isWorking: false,
                            disabled: false,
                            accessibilityLabel: "确认安装转换生成的插件源"
                        ) {
                            install(conversion)
                        }
                    }
                }
            }
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .navigationTitle("转换接口")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityHint("关闭转换页，不安装插件源")
                }
            }
            .onAppear {
                if name.isEmpty, api.isEmpty, let source {
                    name = source.name
                    api = source.api
                }
            }
            .onChange(of: name) { _ in resetPreview() }
            .onChange(of: api) { _ in resetPreview() }
            .alert("转换失败", isPresented: errorBinding) {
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

    private func resetPreview() {
        conversion = nil
        installedSourceId = nil
    }

    private func probe() async {
        isWorking = true
        conversion = nil
        installedSourceId = nil
        defer { isWorking = false }
        do {
            conversion = try await MacCMSPluginConverter.convert(
                name: name,
                api: api,
                headers: source?.api == api ? (source?.headers ?? [:]) : [:])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func install(_ conversion: MacCMSPluginConversion) {
        do {
            let config = try HGPluginStore.install(conversion.packageData)
            if let existing = store.sources.first(where: {
                $0.kind == .hgPlugin && $0.api == config.api
            }) {
                var updated = existing
                updated.name = config.name
                updated.enabled = true
                store.updateSource(updated)
                installedSourceId = existing.id
            } else {
                store.addSource(config)
                installedSourceId = config.id
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func previewSection(_ conversion: MacCMSPluginConversion) -> some View {
        let preview = conversion.preview
        MMFormSection(
            title: "插件预览",
            footer: "预览只做静态校验，未执行生成代码。插件在沙箱中运行，网络仅限声明的精确域名。") {
            previewRow("名称", preview.name)
            MMFormDivider()
            previewRow("版本", preview.version.isEmpty ? "—" : preview.version
                + (preview.installedVersion.map { "（已安装 \($0)，将覆盖）" } ?? ""))
            MMFormDivider()
            previewRow("能力", preview.capabilities.isEmpty
                ? "—" : preview.capabilities.map(capabilityLabel).joined(separator: "、"))
            MMFormDivider()
            previewRow("分类", "\(preview.channels.count) 个")
            MMFormDivider()
            previewRow("接口域名", "\(preview.origins.count) 个")
            MMFormDivider()
            previewRow("媒体域名", "\(preview.mediaOrigins.count) 个")
            MMFormDivider()
            previewRow("代码大小", "\(preview.codeBytes / 1024) KB")
        }
        if !conversion.warnings.isEmpty {
            MMFormSection(title: "提示") {
                ForEach(Array(conversion.warnings.enumerated()), id: \.offset) { index, warning in
                    if index > 0 { MMFormDivider() }
                    Text(warning)
                        .font(MMDesign.Typography.scaled(size: 13.5, relativeTo: .subheadline))
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .mmFormRow()
                        .padding(.vertical, 6)
                        .accessibilityLabel("提示")
                        .accessibilityValue(warning)
                }
            }
        }
    }

    private func capabilityLabel(_ capability: String) -> String {
        switch capability {
        case "home": return "首页"
        case "category": return "分类"
        case "search": return "搜索"
        case "detail": return "详情"
        case "playback": return "播放"
        default: return capability
        }
    }

    private func previewRow(_ title: String, _ value: String) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(MMDesign.Typography.scaled(
                            size: 15, weight: .semibold, relativeTo: .subheadline))
                    Text(value)
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(spacing: 12) {
                    Text(title)
                    Spacer(minLength: 12)
                    Text(value)
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .mmFormRow()
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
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
