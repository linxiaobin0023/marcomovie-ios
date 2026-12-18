import SwiftUI

/// 源管理：列表 / 添加 / 编辑 / 删除 / 设为当前。
struct SourceListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var editingSource: SourceConfig? = nil
    @State private var isAdding = false

    var body: some View {
        Group {
            if store.sources.isEmpty {
                EmptyStateView(title: "还没有内容源",
                               message: "点右上角 + 添加你的第一个源。\nMarcoMovie 不内置任何内容源。",
                               systemImage: "antenna.radiowaves.left.and.right")
            } else {
                List {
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
        .navigationTitle("源管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    isAdding = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $isAdding) {
            SourceEditView(source: nil)
                .environmentObject(store)
        }
        .sheet(item: $editingSource) { source in
            SourceEditView(source: source)
                .environmentObject(store)
        }
    }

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
                    Text(source.kind.displayName)
                        .font(.caption2)
                        .foregroundColor(Theme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.secondaryBackground)
                        .cornerRadius(4)
                    if !source.enabled {
                        Text("已停用")
                            .font(.caption2)
                            .foregroundColor(Theme.accent)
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
            .tint(.orange)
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
