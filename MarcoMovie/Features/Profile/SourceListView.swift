import UIKit
import SwiftUI

/// 源管理：订阅导入/刷新/删除 + 源列表（切换当前源）/ 手动添加 / 编辑 / 删除。
struct SourceListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var editingSource: SourceConfig? = nil
    @State private var isAdding = false
    @State private var isImporting = false
    @State private var refreshingIds: Set<UUID> = []
    @State private var errorMessage: String? = nil
    @State private var noticeMessage: String? = nil
    @ObservedObject private var cspConversion = CspConversionCenter.shared

    var body: some View {
        Group {
            if store.sources.isEmpty && store.subscriptions.isEmpty {
                EmptyStateView(title: "还没有内容源",
                               message: "导入订阅配置，或点右上角 + 手动添加。\nMarcoMovie 不内置任何内容源。",
                               systemImage: "antenna.radiowaves.left.and.right")
                    .overlay(alignment: .bottom) {
                        Button {
                            isImporting = true
                        } label: {
                            Text("导入订阅")
                                .font(.headline)
                                .foregroundColor(MMDesign.onInk)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 10)
                                .background(Theme.accent)
                                .cornerRadius(10)
                        }
                        .padding(.bottom, 48)
                    }
            } else {
                List {
                    if cspConversion.isConverting {
                        Section {
                            HStack(spacing: 12) {
                                ProgressView()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("CSP 引擎准备中…")
                                        .font(.subheadline.weight(.medium))
                                    Text("首次导入需转换插件（约 1–3 分钟），后台进行，不影响其他源使用。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    if !store.subscriptions.isEmpty {
                        Section("订阅") {
                            ForEach(store.subscriptions) { subscription in
                                subscriptionRow(subscription)
                            }
                        }
                    }
                    Section("内容源（\(store.sources.count)）") {
                        ForEach(store.sources) { source in
                            sourceRow(source)
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                store.deleteSource(id: store.sources[index].id)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("源管理")
        .mmPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        isImporting = true
                    } label: {
                        Label("导入订阅", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        isAdding = true
                    } label: {
                        Label("手动添加源", systemImage: "plus")
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $isAdding) {
            SourceEditView(source: nil)
                .environmentObject(store)
        }
        .sheet(isPresented: $isImporting) {
            SubscriptionImportView()
                .environmentObject(store)
        }
        .sheet(item: $editingSource) { source in
            SourceEditView(source: source)
                .environmentObject(store)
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

    private func subscriptionRow(_ subscription: SubscriptionRecord) -> some View {
        let count = store.sources(ofSubscription: subscription.id).count
        let isRefreshing = refreshingIds.contains(subscription.id)
        return HStack(spacing: Theme.spacingM) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .foregroundColor(Theme.accent)
            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                Text(subscription.name)
                    .font(Theme.cardTitleFont)
                    .foregroundColor(Theme.primaryText)
                    .lineLimit(1)
                Text("\(count) 个源 · 更新于 \(Self.dateText(subscription.updatedAt))")
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                Text(subscription.url)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer()
            if isRefreshing {
                ProgressView()
            } else {
                Button {
                    Task { await refresh(subscription) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
            }
        }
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
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                store.deleteSubscription(id: subscription.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                Task { await refresh(subscription) }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .tint(Theme.primaryText)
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
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - 源行

    private func sourceRow(_ source: SourceConfig) -> some View {
        let isCurrent = store.currentSource?.id == source.id
        return HStack(spacing: Theme.spacingM) {
            Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                .foregroundColor(isCurrent ? Theme.accent : Theme.secondaryText)
            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                HStack(spacing: Theme.spacingS) {
                    Text(source.name)
                        .font(Theme.cardTitleFont)
                        .foregroundColor(Theme.primaryText)
                        .lineLimit(1)
                    badge(source.kind.displayName)
                    if !source.isEngineReady {
                        badge("引擎待接入", accent: true)
                    }
                    if !source.enabled {
                        badge("已停用", accent: true)
                    }
                }
                Text(source.api)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer()
            if !isCurrent {
                Button("设为当前") {
                    store.setCurrentSource(id: source.id)
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .tint(Theme.accent)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.setCurrentSource(id: source.id)
        }
        .contextMenu {
            Button {
                store.setCurrentSource(id: source.id)
            } label: {
                Label("设为当前", systemImage: "checkmark.circle")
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
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                store.deleteSource(id: source.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                editingSource = source
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            .tint(MMDesign.warning)
        }
    }

    private func badge(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(accent ? Theme.accent : Theme.secondaryText)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.secondaryBackground)
            .cornerRadius(4)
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
            Form {
                Section("订阅地址") {
                    TextField("https://…/config.json", text: $urlText, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .lineLimit(1...3)
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            urlText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                    Button { isScanning = true } label: {
                        Label("扫码导入", systemImage: "qrcode.viewfinder")
                    }
                }
                Section {
                    Button {
                        Task { await importSubscription() }
                    } label: {
                        HStack {
                            if isWorking {
                                ProgressView()
                            }
                            Text(isWorking ? "导入中…" : "导入")
                        }
                    }
                    .disabled(isWorking || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("支持 TVBox / CatVod 风格 JSON 配置。CSP 源首次导入会在后台转换插件（约 1–3 分钟），其余源可直接使用。")
                }
                if let resultMessage {
                    Section("结果") {
                        Text(resultMessage)
                            .font(Theme.bodyFont)
                    }
                }
            }
            .onAppear { if urlText.isEmpty { urlText = initialURL } }
            .navigationTitle("导入订阅")
            .navigationBarTitleDisplayMode(.inline)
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
            Form {
                Section("基本") {
                    TextField("名称", text: $name)
                    Picker("类型", selection: $kind) {
                        ForEach(SourceKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                }
                Section("接口") {
                    TextField("API 地址", text: $api)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                    TextField("ext（扩展参数，可空）", text: $ext)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    TextField("jar 地址（CSP 源，可空）", text: $jar)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                }
                Section {
                    Toggle("启用", isOn: $enabled)
                }
            }
            .navigationTitle(source == nil ? "添加源" : "编辑源")
            .navigationBarTitleDisplayMode(.inline)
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
