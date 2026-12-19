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
    @State private var activeSearchTask: Task<Void, Never>? = nil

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
            .task {
                if keyword.isEmpty, !initialKeyword.isEmpty {
                    keyword = initialKeyword
                    triggerSearch()
                }
            }
            .onSubmit(of: .search) {
                triggerSearch()
            }
            .onDisappear {
                activeSearchTask?.cancel()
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
                .onSubmit { triggerSearch() }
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
                LazyVStack(alignment: .leading, spacing: Theme.spacingL) {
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
            .refreshable { await search(forceRefresh: true) }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func triggerSearch(forceRefresh: Bool = false) {
        activeSearchTask?.cancel()
        activeSearchTask = Task { await search(forceRefresh: forceRefresh) }
    }

    private func search(forceRefresh: Bool = false) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if scope == 1 {
            await aggregateSearch(keyword: trimmed, forceRefresh: forceRefresh)
        } else {
            await singleSearch(keyword: trimmed)
        }
    }

    private func singleSearch(keyword trimmed: String) async {
        guard let source = store.currentSource else { return }
        isLoading = true
        defer { isLoading = false }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let items = try await Self.searchWithTimeout(source: source, keyword: trimmed, page: 1, timeoutSeconds: 10)
            guard !Task.isCancelled else { return }
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: !items.isEmpty)
            results = Self.dedupe(items)
            page = 1
            hasMore = !results.isEmpty
            hasSearched = true
            AppLogger.shared.log("SEARCH", "源 \(source.name) 搜索「\(trimmed)」: \(results.count) 条 \(Int(elapsed))ms")
        } catch {
            guard !Task.isCancelled else { return }
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000, succeeded: false)
            AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    /// 聚合搜索（智能分层竞速 + 并发闸门 + 可真退出硬超时 + 180ms 批量合入 UI）：
    /// 1. 按 SourceHealthTracker 历史延迟与引擎速度排序，快源优先调度，首批结果百毫秒级出屏；
    /// 2. 滑动窗口总并发上限 8（CSP 串行不挤爆线程、避免耗尽 GCD 64 线程池）；
    /// 3. 单源 8 秒真正可退出的硬超时（不再被不可取消的底层任务拖到 30s）。
    private func aggregateSearch(keyword trimmed: String, forceRefresh: Bool = false) async {
        let rawSources = searchableSources
        guard !rawSources.isEmpty else {
            errorMessage = "没有可搜索的源（引擎待接入的源不参与聚合搜索）。"
            return
        }
        // 按历史响应速度 + 引擎类型分层排序，确保最快出首批结果。
        let ordered = rawSources.enumerated().sorted { a, b in
            SourceHealthTracker.shared.searchPriorityScore(for: a.element)
                < SourceHealthTracker.shared.searchPriorityScore(for: b.element)
        }

        let cacheKey = "agg#\(trimmed.lowercased())#\(rawSources.count)"
        if !forceRefresh,
           case .fresh(let cached) = LocalCache.shared.lookup(namespace: "search", key: cacheKey, as: [CachedSearchGroup].self, readDisk: false) {
            let restored = cached.compactMap { entry -> SearchGroup? in
                guard let src = store.source(byId: entry.sourceId), !entry.items.isEmpty else { return nil }
                return SearchGroup(source: src, items: entry.items)
            }
            if !restored.isEmpty {
                hasSearched = true
                groups = restored
                aggregatePage = 1
                aggregateHasMore = true
                failedSourceCount = 0
                isLoading = false
                return
            }
        }

        isLoading = true
        hasSearched = true
        groups = []
        failedSourceCount = 0
        aggregatePage = 1
        aggregateHasMore = false
        loadMoreFailed = false
        defer { isLoading = false }

        let maxConcurrent = 8
        var collected: [(Int, SearchGroup)] = []
        var failures = 0
        var lastFlush = CFAbsoluteTimeGetCurrent()
        var pendingUIUpdate = false

        await withTaskGroup(of: (Int, SearchGroup?, Bool).self) { group in
            var nextIdx = 0
            func enqueueNext() {
                while nextIdx < ordered.count {
                    let (origIndex, source) = ordered[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        if Task.isCancelled { return (origIndex, nil, false) }
                        let t0 = CFAbsoluteTimeGetCurrent()
                        do {
                            let items = try await Self.searchWithTimeout(source: source, keyword: trimmed, page: 1, timeoutSeconds: 8)
                            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                            let deduped = Self.dedupe(items)
                            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: !deduped.isEmpty)
                            return (origIndex, deduped.isEmpty ? nil : SearchGroup(source: source, items: deduped), false)
                        } catch {
                            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: false)
                            return (origIndex, nil, true)
                        }
                    }
                    break
                }
            }

            for _ in 0..<min(maxConcurrent, ordered.count) {
                enqueueNext()
            }

            for await (index, result, failed) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let result {
                    collected.append((index, result))
                    pendingUIUpdate = true
                } else if failed {
                    failures += 1
                }
                let now = CFAbsoluteTimeGetCurrent()
                // 首批立即出屏，后续每 180ms 批量刷新一次，杜绝高频整页重排。
                if pendingUIUpdate && (collected.count == 1 || now - lastFlush >= 0.18) {
                    groups = collected.map { $0.1 }
                    failedSourceCount = failures
                    lastFlush = now
                    pendingUIUpdate = false
                }
                enqueueNext()
            }
        }

        guard !Task.isCancelled else { return }
        groups = collected.map { $0.1 }
        failedSourceCount = failures
        aggregateHasMore = !groups.isEmpty
        if !groups.isEmpty {
            let cachedPayload = groups.map { CachedSearchGroup(sourceId: $0.source.id, items: $0.items) }
            LocalCache.shared.store(cachedPayload, namespace: "search", key: cacheKey, ttl: 300, staleTTL: 300, persistToDisk: false)
        }
        let total = groups.reduce(0) { $0 + $1.items.count }
        AppLogger.shared.log("SEARCH", "聚合搜索「\(trimmed)」: \(rawSources.count) 源, 命中 \(groups.count) 源共 \(total) 条, 失败/无结果 \(failedSourceCount)")
    }

    private struct CachedSearchGroup: Codable {
        let sourceId: UUID
        let items: [MediaItem]
    }

    private static func dedupe(_ items: [MediaItem]) -> [MediaItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    /// 真正可立即退出的单源搜索超时：不依赖底层 continuation 是否配合取消，
    /// 超时或父 Task 取消时立刻释放调用方并向底层任务发送 cancel()。
    private static func searchWithTimeout(source: SourceConfig,
                                          keyword: String,
                                          page: Int = 1,
                                          timeoutSeconds: TimeInterval = 8) async throws -> [MediaItem] {
        let stateLock = NSLock()
        var resumed = false
        var continuationRef: CheckedContinuation<[MediaItem], Error>?

        let workTask = Task.detached(priority: .userInitiated) {
            try await EngineRegistry.shared.engine(for: source)
                .search(config: source, keyword: keyword, page: page)
        }
        let timerTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            workTask.cancel()
            stateLock.lock()
            let shouldResume = !resumed
            resumed = true
            let cont = continuationRef
            continuationRef = nil
            stateLock.unlock()
            if shouldResume {
                cont?.resume(throwing: EngineError.network("搜索超时"))
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                stateLock.lock()
                if resumed {
                    stateLock.unlock()
                    cont.resume(throwing: EngineError.network("搜索超时"))
                    return
                }
                continuationRef = cont
                stateLock.unlock()

                Task.detached(priority: .userInitiated) {
                    do {
                        let value = try await workTask.value
                        timerTask.cancel()
                        stateLock.lock()
                        let shouldResume = !resumed
                        resumed = true
                        let c = continuationRef
                        continuationRef = nil
                        stateLock.unlock()
                        if shouldResume { c?.resume(returning: value) }
                    } catch {
                        timerTask.cancel()
                        stateLock.lock()
                        let shouldResume = !resumed
                        resumed = true
                        let c = continuationRef
                        continuationRef = nil
                        stateLock.unlock()
                        if shouldResume { c?.resume(throwing: error) }
                    }
                }
            }
        } onCancel: {
            workTask.cancel()
            timerTask.cancel()
            stateLock.lock()
            let shouldResume = !resumed
            resumed = true
            let c = continuationRef
            continuationRef = nil
            stateLock.unlock()
            if shouldResume { c?.resume(throwing: CancellationError()) }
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
            var idx = 0
            let limit = 6
            func enqueue() {
                guard idx < current.count else { return }
                let g = current[idx]
                idx += 1
                group.addTask {
                    do {
                        let items = try await Self.searchWithTimeout(source: g.source, keyword: trimmed, page: nextPage, timeoutSeconds: 10)
                        return (g.source.id, items, false)
                    } catch {
                        return (g.source.id, [], true)
                    }
                }
            }
            for _ in 0..<min(limit, current.count) { enqueue() }
            for await (sourceId, fetched, failed) in group {
                enqueue()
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
