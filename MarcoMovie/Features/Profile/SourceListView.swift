import UIKit
import SwiftUI

/// 源管理：订阅导入/刷新/删除 + 源列表（切换当前源）/ 手动添加 / 编辑 / 删除。
struct SourceListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var editingSource: SourceConfig? = nil
    @State private var isAdding = false
    @State private var isImporting = false
    @State private var isImportingPlugin = false
    @State private var refreshingIds: Set<UUID> = []
    @State private var errorMessage: String? = nil
    @State private var noticeMessage: String? = nil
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
                .accessibilityHint("导入订阅、导入插件包或手动添加源")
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
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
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
                Text(subscription.url)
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
                    store.deleteSubscription(id: subscription.id)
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
                store.deleteSubscription(id: subscription.id)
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
                    store.setCurrentSource(id: source.id)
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
                            if !source.isEngineReady {
                                badge("引擎待接入", accent: true)
                            }
                            if !source.enabled {
                                badge("已停用", accent: true)
                            }
                        }
                        Text(source.api)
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
                    Button { store.setCurrentSource(id: source.id) } label: {
                        Label("设为当前", systemImage: "checkmark.circle")
                    }
                }
                Button { editingSource = source } label: {
                    Label("编辑", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    store.deleteSource(id: source.id)
                } label: { Label("删除", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.callout.weight(.semibold))
                    .foregroundColor(MMDesign.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("源 \(source.name) 的更多操作")
            .accessibilityHint("包含编辑和删除")
        }
        .mmFormRow()
        .padding(.vertical, 8)
        .contextMenu {
            if selectable && !isCurrent {
                Button {
                    store.setCurrentSource(id: source.id)
                } label: {
                    Label("设为当前", systemImage: "checkmark.circle")
                }
            }
            Button {
                editingSource = source
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            Button(role: .destructive) {
                store.deleteSource(id: source.id)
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

// MARK: - 订阅导入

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

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection(title: "订阅地址",
                              footer: "支持 TVBox / CatVod 风格 JSON 配置。CSP 源首次导入会在后台转换插件（约 1–3 分钟），其余源可直接使用。") {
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

    private func importSubscription() async {
        let urlString = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        isWorking = true
        defer { isWorking = false }
        // 同 URL 已导入则复用订阅 id（等价刷新，保留源 id）。
        let existing = store.subscriptions.first { $0.url == urlString }
        let subscriptionId = existing?.id ?? UUID()
        do {
            let parsed = try await SubscriptionImporter.fetch(urlString: urlString,
                                                              subscriptionId: subscriptionId)
            let host = URL(string: urlString)?.host ?? "订阅"
            let record = SubscriptionRecord(
                id: subscriptionId,
                url: urlString,
                name: existing?.name ?? host,
                spiderJar: parsed.spiderJar,
                siteCount: parsed.sites.count,
                updatedAt: Date(),
                createdAt: existing?.createdAt ?? Date()
            )
            store.applySubscription(record, parsed: parsed)
            // CSP jar 后台预转换（首次约 161 秒），进度在源管理页横幅展示。
            CspEngine.prewarm(sources: parsed.sites)
            let ready = parsed.sites.filter { $0.isEngineReady }.count
            let pending = parsed.sites.count - ready
            resultMessage = "导入成功：共 \(parsed.sites.count) 个源，可用 \(ready) 个"
                + (pending > 0 ? "，引擎待接入 \(pending) 个（Python/CSP 等）。" : "。")
                + parsed.noticeSuffix
            AppLogger.shared.log("SUB", "导入完成 url host=\(host) sites=\(parsed.sites.count) ready=\(ready)")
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
