import SwiftUI

/// 搜索页：当前源搜索（可翻页）/ 全部源聚合搜索（并发、渐进出结果、按源分组）。
struct SearchView: View {
    var initialKeyword: String = ""
    /// 推入版（首页/AI/榜单跳入）：不自带 NavigationStack，显示系统返回。
    var embedded: Bool = false
    @EnvironmentObject private var store: AppStore

    @State private var keyword = ""
    @State private var scope = 1 // 0 当前源 / 1 全部源
    @State private var results: [MediaItem] = []
    @State private var page = 1
    @State private var groups: [SearchGroup] = []
    @State private var isLoading = false
    @State private var hasSearched = false
    @State private var failedSourceCount = 0
    @State private var errorMessage: String? = nil
    @State private var aiKeywords: [String] = []
    @State private var aiLoading = false
    @State private var hasMore = false
    @State private var isLoadingMore = false
    @State private var loadMoreFailed = false
    @State private var aggregatePage = 1
    @State private var aggregateHasMore = false

    private struct SearchGroup: Identifiable {
        let source: SourceConfig
        var items: [MediaItem]
        var id: UUID { source.id }
    }

    /// 可参与聚合搜索的源：启用、引擎已接入、未声明不可搜索。
    private var searchableSources: [SourceConfig] {
        store.sources.filter { $0.enabled && $0.isEngineReady && $0.searchable != false }
    }

    var body: some View {
        Group {
            if embedded {
                contentView
            } else {
                NavigationStack { contentView }
            }
        }
    }

    private var contentView: some View {
            VStack(spacing: 0) {
                if !embedded { MMRootHeader(title: "搜索") }
                searchField
                    .padding(.top, embedded ? 12 : 0)
                MMSegmented(options: [(0, "当前源"), (1, "全部源（\(searchableSources.count)）")],
                            selection: $scope)
                    .padding(.horizontal, MMDesign.Space.page)
                    .padding(.top, 12)
                    .padding(.bottom, 4)

                if AIService.isEnabled {
                    aiBar
                }
                content
            }
            .navigationBarHidden(!embedded)
            .navigationTitle(embedded ? "搜索" : "")
            .toolbarBackground(embedded ? .visible : .hidden, for: .navigationBar)
            .mmPageBackground()
            .mmAnimation(MMDesign.Motion.spring, value: scope)
            .mmAnimation(MMDesign.Motion.fade, value: isLoading)
            .mmAnimation(MMDesign.Motion.spring, value: hasSearched)
            .mmAnimation(MMDesign.Motion.spring, value: results.isEmpty)
            .mmAnimation(MMDesign.Motion.spring, value: groups.count)
            .task {
                if keyword.isEmpty, !initialKeyword.isEmpty {
                    keyword = initialKeyword
                    await search()
                }
            }
            .onSubmit(of: .search) {
                Task { await search() }
            }
            .alert("出错了", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
    }

    /// 玻璃搜索框（自绘，替代 searchable 导航抽屉，避免导航高度变化抖动）。
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(MMDesign.textTertiary)
            TextField("输入关键词", text: $keyword)
                .font(.system(size: 15))
                .foregroundColor(MMDesign.textPrimary)
                .submitLabel(.search)
                .onSubmit { Task { await search() } }
            if !keyword.isEmpty {
                Button { keyword = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(MMDesign.textTertiary)
                }
                .accessibilityLabel("清空")
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 50)
        .mmGlass(radius: 25)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 4)
    }

    /// AI 搜索理解：自然语言描述 → 关键词 chips，点一个直接搜。
    @ViewBuilder
    private var aiBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    Task { await interpretWithAI() }
                } label: {
                    HStack(spacing: 6) {
                        if aiLoading {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 13, weight: .medium))
                        }
                        Text(aiLoading ? "AI 理解中…" : "AI 理解这句话")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(height: 34)
                    .padding(.horizontal, 14)
                    .mmGlass(radius: 17)
                }
                .buttonStyle(MMPressStyle())
                .disabled(aiLoading || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                .opacity(keyword.trimmingCharacters(in: .whitespaces).isEmpty ? 0.45 : 1)
                Text("如：想看诺兰那种烧脑的")
                    .font(.system(size: 12.5))
                    .foregroundColor(MMDesign.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            if !aiKeywords.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(aiKeywords, id: \.self) { word in
                            MMChip(title: word, isSelected: keyword == word) {
                                keyword = word
                                Task { await search() }
                            }
                        }
                    }
                    .padding(.horizontal, MMDesign.Space.page)
                }
                .padding(.horizontal, -MMDesign.Space.page)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 12)
    }

    private func interpretWithAI() async {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        aiLoading = true
        defer { aiLoading = false }
        do {
            aiKeywords = try await AIService.interpretSearch(query)
            AppLogger.shared.log("AI", "搜索理解「\(query)」-> \(aiKeywords.joined(separator: "/"))")
            if aiKeywords.isEmpty {
                errorMessage = "AI 没理解出关键词，换个说法试试。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.sources.isEmpty {
            EmptyStateView(title: "还没有内容源",
                           message: "先添加一个源，再来搜索。",
                           systemImage: "antenna.radiowaves.left.and.right")
        } else if !hasSearched {
            EmptyStateView(title: scope == 1 ? "聚合搜索" : "搜索\(store.currentSource?.name ?? "")",
                           message: "输入片名关键词开始搜索。",
                           systemImage: "magnifyingglass")
        } else if scope == 1 {
            aggregateContent
        } else {
            singleContent
        }
    }

    @ViewBuilder
    private var singleContent: some View {
        if isLoading && results.isEmpty {
            LoadingView(message: "搜索中…")
                .transition(.mmStateSwap)
        } else if results.isEmpty {
            EmptyStateView(title: "没有找到结果",
                           message: "换个关键词，或切到全部源试试。",
                           systemImage: "film")
        } else if let source = store.currentSource {
            ScrollView {
                VStack(spacing: Theme.spacingM) {
                    MediaGrid(items: results) { item in
                        DetailView(item: item, source: source)
                    }
                    MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                                     hasMore: hasMore,
                                     loadFailed: loadMoreFailed) {
                        Task { await loadMore() }
                    }
                }
            }
            .refreshable { await search() }
        }
    }

    @ViewBuilder
    private var aggregateContent: some View {
        if groups.isEmpty && !isLoading {
            EmptyStateView(title: "没有找到结果",
                           message: failedSourceCount > 0
                               ? "\(failedSourceCount) 个源搜索失败或超时，换个关键词再试。"
                               : "换个关键词试试。",
                           systemImage: "film")
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.spacingL) {
                    if isLoading {
                        HStack(spacing: Theme.spacingS) {
                            ProgressView()
                            Text("正在搜索 \(searchableSources.count) 个源…已出 \(groups.count) 个")
                                .font(Theme.captionFont)
                                .foregroundColor(Theme.secondaryText)
                        }
                        .padding(.horizontal, Theme.spacingL)
                    } else if failedSourceCount > 0 {
                        Text("\(failedSourceCount) 个源搜索失败或超时")
                            .font(Theme.captionFont)
                            .foregroundColor(Theme.secondaryText)
                            .padding(.horizontal, Theme.spacingL)
                    }
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: Theme.spacingS) {
                            SectionHeader(title: group.source.name,
                                          subtitle: "\(group.items.count) 条")
                            MediaGrid(items: group.items) { item in
                                DetailView(item: item, source: group.source)
                            }
                        }
                    }
                    if !isLoading {
                        MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                                         hasMore: aggregateHasMore,
                                         loadFailed: loadMoreFailed) {
                            Task { await loadMoreAggregate() }
                        }
                    }
                }
                .padding(.vertical, Theme.spacingM)
            }
            .refreshable { await search() }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func search() async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if scope == 1 {
            await aggregateSearch(keyword: trimmed)
        } else {
            await singleSearch(keyword: trimmed)
        }
    }

    private func singleSearch(keyword trimmed: String) async {
        guard let source = store.currentSource else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            results = try await engine.search(config: source, keyword: trimmed, page: 1)
            page = 1
            hasMore = !results.isEmpty
            hasSearched = true
            AppLogger.shared.log("SEARCH", "源 \(source.name) 搜索「\(trimmed)」: \(results.count) 条")
        } catch {
            AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    /// 聚合搜索：全部可搜源并发（单源 15 秒超时），谁先回来谁先展示；
    /// 失败/超时只计数不弹窗。结果按源顺序稳定排列。
    private func aggregateSearch(keyword trimmed: String) async {
        let sources = searchableSources
        guard !sources.isEmpty else {
            errorMessage = "没有可搜索的源（引擎待接入的源不参与聚合搜索）。"
            return
        }
        isLoading = true
        hasSearched = true
        groups = []
        failedSourceCount = 0
        aggregatePage = 1
        aggregateHasMore = false
        loadMoreFailed = false
        defer { isLoading = false }

        await withTaskGroup(of: (Int, SearchGroup?, Bool).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    do {
                        let items = try await Self.searchWithTimeout(source: source, keyword: trimmed)
                        let deduped = Self.dedupe(items)
                        return (index, deduped.isEmpty ? nil : SearchGroup(source: source, items: deduped), false)
                    } catch {
                        return (index, nil, true)
                    }
                }
            }
            var collected: [(Int, SearchGroup)] = []
            var failures = 0
            for await (index, result, failed) in group {
                if let result {
                    collected.append((index, result))
                    groups = collected.sorted { $0.0 < $1.0 }.map { $0.1 }
                } else if failed {
                    failures += 1
                    failedSourceCount = failures
                }
            }
        }
        aggregateHasMore = !groups.isEmpty
        let total = groups.reduce(0) { $0 + $1.items.count }
        AppLogger.shared.log("SEARCH", "聚合搜索「\(trimmed)」: \(sources.count) 源, 命中 \(groups.count) 源共 \(total) 条, 失败/无结果 \(failedSourceCount)")
    }

    private static func dedupe(_ items: [MediaItem]) -> [MediaItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    /// 单源搜索 15 秒超时：慢源不拖住聚合结果。
    private static func searchWithTimeout(source: SourceConfig, keyword: String) async throws -> [MediaItem] {
        try await withThrowingTaskGroup(of: [MediaItem].self) { group in
            group.addTask {
                try await EngineRegistry.shared.engine(for: source)
                    .search(config: source, keyword: keyword, page: 1)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                throw EngineError.network("搜索超时")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw EngineError.network("搜索无响应")
            }
            return first
        }
    }

    private func loadMore() async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let source = store.currentSource,
              hasMore, !isLoading, !isLoadingMore else { return }
        isLoadingMore = true
        loadMoreFailed = false
        defer { isLoadingMore = false }
        let engine = EngineRegistry.shared.engine(for: source)
        // 整页重复不误判到底：推进页码连试最多 3 页，源站真空页才到底。
        for _ in 0..<3 {
            do {
                let more = try await engine.search(config: source, keyword: trimmed, page: page + 1)
                if more.isEmpty {
                    hasMore = false
                    AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」第 \(page + 1) 页为空，已无更多")
                    return
                }
                page += 1
                let existing = Set(results.map { $0.id })
                let fresh = more.filter { !existing.contains($0.id) }
                AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」第 \(page) 页: 返回 \(more.count) 条, 新增 \(fresh.count) 条")
                if !fresh.isEmpty {
                    results.append(contentsOf: fresh)
                    return
                }
            } catch {
                loadMoreFailed = true
                AppLogger.shared.log("SEARCH", "搜索加载更多失败: \(error.localizedDescription)")
                return
            }
        }
    }

    /// 聚合搜索上拉：各命中源并发翻下一页，去重追加到各自分组；
    /// 任一源有新增则还有下一页，全部空/重复才到底。
    private func loadMoreAggregate() async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, aggregateHasMore, !isLoading, !isLoadingMore else { return }
        isLoadingMore = true
        loadMoreFailed = false
        defer { isLoadingMore = false }
        let nextPage = aggregatePage + 1
        let current = groups
        var anyFresh = false
        var anyError = false
        await withTaskGroup(of: (UUID, [MediaItem], Bool).self) { group in
            for g in current {
                group.addTask {
                    do {
                        let items = try await EngineRegistry.shared.engine(for: g.source)
                            .search(config: g.source, keyword: trimmed, page: nextPage)
                        return (g.source.id, items, false)
                    } catch {
                        return (g.source.id, [], true)
                    }
                }
            }
            for await (sourceId, fetched, failed) in group {
                if failed { anyError = true; continue }
                guard let idx = groups.firstIndex(where: { $0.source.id == sourceId }) else { continue }
                let existing = Set(groups[idx].items.map { $0.id })
                let fresh = Self.dedupe(fetched).filter { !existing.contains($0.id) }
                if !fresh.isEmpty {
                    groups[idx].items.append(contentsOf: fresh)
                    anyFresh = true
                }
            }
        }
        aggregatePage = nextPage
        if anyFresh {
            AppLogger.shared.log("SEARCH", "聚合搜索第 \(nextPage) 页有新增")
        } else if anyError {
            loadMoreFailed = true
            aggregatePage = nextPage - 1
            AppLogger.shared.log("SEARCH", "聚合搜索翻页失败，可重试")
        } else {
            aggregateHasMore = false
            AppLogger.shared.log("SEARCH", "聚合搜索已无更多结果")
        }
    }
}
