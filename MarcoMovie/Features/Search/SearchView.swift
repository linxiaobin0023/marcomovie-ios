import SwiftUI

/// 搜索页：关键词搜索当前源，结果海报网格，支持加载下一页。
struct SearchView: View {
    @EnvironmentObject private var store: AppStore

    @State private var keyword = ""
    @State private var results: [MediaItem] = []
    @State private var page = 1
    @State private var isLoading = false
    @State private var hasSearched = false
    @State private var errorMessage: String? = nil

    var body: some View {
        NavigationStack {
            Group {
                if store.currentSource == nil {
                    EmptyStateView(title: "还没有内容源",
                                   message: "先添加一个源，再来搜索。",
                                   systemImage: "antenna.radiowaves.left.and.right")
                } else if isLoading && results.isEmpty {
                    LoadingView(message: "搜索中…")
                } else if !hasSearched {
                    EmptyStateView(title: "搜索\(store.currentSource?.name ?? "")",
                                   message: "输入片名关键词开始搜索。",
                                   systemImage: "magnifyingglass")
                } else if results.isEmpty {
                    EmptyStateView(title: "没有找到结果",
                                   message: "换个关键词，或切换到其他源试试。",
                                   systemImage: "film")
                } else if let source = store.currentSource {
                    ScrollView {
                        VStack(spacing: Theme.spacingM) {
                            MediaGrid(items: results) { item in
                                DetailView(item: item, source: source)
                            }
                            Button {
                                Task { await loadMore() }
                            } label: {
                                if isLoading {
                                    ProgressView()
                                } else {
                                    Text("加载更多")
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.accent)
                            .disabled(isLoading)
                            .padding(.bottom, Theme.spacingL)
                        }
                    }
                }
            }
            .navigationTitle("搜索")
            .searchable(text: $keyword, prompt: "输入关键词")
            .onSubmit(of: .search) {
                Task { await search() }
            }
            .alert("出错了", isPresented: errorBinding) {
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

    private func search() async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let source = store.currentSource else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            results = try await engine.search(config: source, keyword: trimmed, page: 1)
            page = 1
            hasSearched = true
            AppLogger.shared.log("SEARCH", "源 \(source.name) 搜索「\(trimmed)」: \(results.count) 条")
        } catch {
            AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let source = store.currentSource else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let more = try await engine.search(config: source, keyword: trimmed, page: page + 1)
            if more.isEmpty {
                AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」已无更多结果")
            } else {
                results.append(contentsOf: more)
                page += 1
            }
        } catch {
            AppLogger.shared.log("SEARCH", "搜索加载更多失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }
}
