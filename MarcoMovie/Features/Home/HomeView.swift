import SwiftUI

/// 首页：当前源分类横滑 + 海报网格 + 下拉刷新；无源时引导添加。
struct HomeView: View {
    @EnvironmentObject private var store: AppStore

    @State private var categories: [MediaCategory] = []
    @State private var homeItems: [MediaItem] = []
    @State private var items: [MediaItem] = []
    @State private var selectedCategoryId: String? = nil // nil = 推荐
    @State private var isLoading = false
    @State private var errorMessage: String? = nil

    var body: some View {
        NavigationStack {
            Group {
                if store.currentSource == nil {
                    EmptyStateView(
                        title: "还没有内容源",
                        message: "MarcoMovie 不内置任何内容源。\n添加你自己的源后即可浏览。",
                        systemImage: "antenna.radiowaves.left.and.right",
                        actionTitle: nil,
                        action: nil
                    )
                    .overlay(alignment: .bottom) {
                        NavigationLink {
                            SourceListView()
                        } label: {
                            Text("去添加源")
                                .font(.headline)
                                .foregroundColor(.white)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 10)
                                .background(Theme.accent)
                                .cornerRadius(10)
                        }
                        .padding(.bottom, 48)
                    }
                } else if isLoading && items.isEmpty {
                    LoadingView()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.spacingM) {
                            categoryBar
                            if items.isEmpty && !isLoading {
                                EmptyStateView(title: "暂无内容",
                                               message: "当前源没有返回条目，下拉刷新重试。",
                                               systemImage: "film")
                                    .frame(minHeight: 300)
                            } else if let source = store.currentSource {
                                MediaGrid(items: items) { item in
                                    DetailView(item: item, source: source)
                                }
                            }
                        }
                        .padding(.top, Theme.spacingS)
                    }
                    .refreshable {
                        await reload()
                    }
                }
            }
            .navigationTitle(store.currentSource?.name ?? "首页")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink {
                        SourceListView()
                    } label: {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                    }
                }
            }
            .alert("出错了", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task(id: store.currentSourceId) {
                await reload()
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    // MARK: - 分类横滑

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.spacingS) {
                chip(title: "推荐", isSelected: selectedCategoryId == nil) {
                    selectedCategoryId = nil
                    items = homeItems
                }
                ForEach(categories) { category in
                    chip(title: category.name, isSelected: selectedCategoryId == category.id) {
                        Task { await loadCategory(category) }
                    }
                }
            }
            .padding(.horizontal, Theme.spacingL)
        }
    }

    private func chip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .white : Theme.primaryText)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(isSelected ? Theme.accent : Theme.secondaryBackground)
                .cornerRadius(16)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 数据加载

    private func reload() async {
        guard let source = store.currentSource else {
            categories = []
            homeItems = []
            items = []
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.home(config: source)
            categories = result.categories
            homeItems = result.items
            selectedCategoryId = nil
            items = result.items
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载完成: 分类 \(result.categories.count) / 条目 \(result.items.count)")
        } catch {
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    private func loadCategory(_ category: MediaCategory) async {
        guard let source = store.currentSource else { return }
        selectedCategoryId = category.id
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            items = try await engine.category(config: source, categoryId: category.id, page: 1)
        } catch {
            AppLogger.shared.log("HOME", "分类 \(category.name) 加载失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }
}
