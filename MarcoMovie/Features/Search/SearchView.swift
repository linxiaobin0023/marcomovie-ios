import SwiftUI

/// 搜索页：当前源搜索（可翻页）/ 全部源聚合搜索（并发、渐进出结果、按源分组）。
struct SearchView: View {
    var initialKeyword: String = ""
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

    private struct SearchGroup: Identifiable {
        let source: SourceConfig
        let items: [MediaItem]
        var id: UUID { source.id }
    }

    /// 可参与聚合搜索的源：启用、引擎已接入、未声明不可搜索。
    private var searchableSources: [SourceConfig] {
        store.sources.filter { $0.enabled && $0.isEngineReady && $0.searchable != false }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("范围", selection: $scope) {
                    Text("当前源").tag(0)
                    Text("全部源（\(searchableSources.count)）").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Theme.spacingL)
                .padding(.vertical, Theme.spacingM)

                if AIService.isEnabled {
                    aiBar
                }
                content
            }
            .navigationTitle("搜索")
            .mmNavigationBar()
            .mmPageBackground()
            .searchable(text: $keyword, placement: .navigationBarDrawer(displayMode: .always), prompt: "输入关键词")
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
                }
                .padding(.vertical, Theme.spacingM)
            }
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
