import SwiftUI

/// 搜索页：当前源搜索（可翻页）/ 全部源聚合搜索（并发、渐进出结果、按源分组）。
struct SearchView: View {
    var initialKeyword: String = ""
    /// 验收直达单源搜索（0 当前源 / 1 全部源），正常入口默认聚合。
    var initialScope: Int = 1
    /// 推入版（首页/AI/榜单跳入）：不自带 NavigationStack，显示系统返回。
    var embedded: Bool = false
    @EnvironmentObject private var store: AppStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var keyword = ""
    @State private var scope: Int
    init(initialKeyword: String = "", initialScope: Int = 1, embedded: Bool = false) {
        self.initialKeyword = initialKeyword
        self.initialScope = initialScope
        self.embedded = embedded
        _scope = State(initialValue: initialScope)
    }
    @State private var results: [MediaItem] = []
    @State private var page = 1
    @State private var groups: [SearchGroup] = []
    @State private var isLoading = false
    /// 已搜索标记按 scope 独立：旧实现两 scope 共用 hasSearched，
    /// 聚合搜完切当前源（或反之）会直接显示另一 scope 的假空态。
    @State private var hasSearchedSingle = false
    @State private var hasSearchedAggregate = false
    /// 失败单独态：搜索失败与「没有找到结果」严格区分，带重试。
    @State private var singleFailure: String? = nil
    @State private var aggregateFailure: String? = nil
    @State private var failedSourceCount = 0
    @State private var errorMessage: String? = nil
    @State private var aiKeywords: [String] = []
    @State private var aiLoading = false
    @State private var hasMore = false
    @State private var isLoadingMore = false
    @State private var loadMoreFailed = false
    @State private var aggregatePage = 1
    @State private var aggregateHasMore = false
    /// 已搜索关键词快照（按 scope 独立）：翻页用快照，改输入框不回车
    /// 不会把新词结果追加到旧列表；切 scope 时据此判断是否需重搜。
    @State private var singleKeyword = ""
    @State private var aggregateKeyword = ""
    /// 结果来源戳：单源结果绑定源 id + 配置指纹 + 关键词；聚合结果
    /// 绑定关键词 + 可搜索源集合指纹。戳与当前上下文不一致的旧结果
    /// 不上屏（切源/改配/换词后旧内容不冒充），上拉凭戳+代际校验。
    private struct SingleStamp: Equatable {
        let sourceId: UUID?
        let fingerprint: String?
        let keyword: String
    }
    private struct AggregateStamp: Equatable {
        let keyword: String
        let setFingerprint: String
    }
    @State private var resultsStamp: SingleStamp? = nil
    @State private var aggregateStamp: AggregateStamp? = nil
    /// 搜索代际：旧搜索/旧上拉晚到不覆盖新上下文（refreshable 直调
    /// search 不经 activeSearchTask 取消，靠代际兜底；两者并存）。
    @State private var searchGeneration = 0
    @State private var activeSearchTask: Task<Void, Never>? = nil
    /// 上拉令牌：旧上拉结束时不误清新上拉的 isLoadingMore。
    @State private var loadMoreToken = 0
    /// 聚合卡（治理层增量合并结果）：groups 仍是数据源（缓存/上拉/戳校验
    /// 不变），每批到达时由 refreshAggregateCards() 重算并稳定卡序，
    /// 慢源后到只追加入口/尾部新卡，不打乱已展示顺序。
    @State private var aggregateCards: [AggregatedSearchCard] = []
    @State private var aggregateCardOrder: [String] = []
    /// 本轮参与聚合的源总数（summary 分母；缓存恢复时为恢复组数）。
    @State private var aggregateTotalSources = 0
    /// 影视条目点击目标（聚合卡/选源/单源），走 navigationDestination。
    @State private var detailTarget: DetailTarget?
    /// 短剧条目点击目标：进短剧形态而非影视详情（资源隔离分流）。
    @State private var shortTarget: ShortDramaModeTarget?
    /// 多源卡选源弹窗的当前卡。
    @State private var sourcePickerCard: AggregatedSearchCard?

    private struct DetailTarget: Identifiable, Hashable {
        let item: MediaItem
        let sourceId: UUID
        var id: String { "\(sourceId.uuidString)|\(item.id)" }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    }

    /// 可搜索源集合指纹（直接读 AppStore 预计算缓存，搜索打字每键 O(1)，零全源排序哈希）。
    private var searchableSetFingerprint: String {
        store.searchableSetFingerprint
    }

    private var currentSourceIdentity: String {
        guard let source = store.currentSource else { return "none" }
        return "\(source.id.uuidString)#\(store.fingerprint(for: source))"
    }

    private func singleStampIsCurrent(_ stamp: SingleStamp?) -> Bool {
        guard let stamp, let current = store.currentSource else { return false }
        return stamp.sourceId == current.id
            && stamp.fingerprint == store.fingerprint(for: current)
    }

    /// 只展示戳与当前源一致的单源结果；详情用戳源而非可能已切换的当前源。
    private var visibleResults: [MediaItem] {
        singleStampIsCurrent(resultsStamp) ? results : []
    }

    private var resultsSource: SourceConfig? {
        resultsStamp?.sourceId.flatMap { store.source(byId: $0) } ?? store.currentSource
    }

    /// 聚合分组逐组校验：源已删/已停用/不可搜/配置已改的分组整组下屏，不串片。
    private var visibleGroups: [SearchGroup] {
        groups.filter { group in
            guard let current = store.source(byId: group.source.id),
                  current.enabled, current.isEngineReady, current.searchable != false
            else { return false }
            return store.fingerprint(for: current) == group.sourceFingerprint
        }
    }

    private struct SearchGroup: Identifiable {
        let source: SourceConfig
        let sourceFingerprint: String
        var items: [MediaItem]
        var id: UUID { source.id }
    }

    /// 可参与聚合搜索的源：启用、引擎已接入、未声明不可搜索。
    private var searchableSources: [SourceConfig] {
        store.sources.filter { $0.enabled && $0.isEngineReady && $0.searchable != false }
    }

    /// 本轮聚合汇总：命中/空/失败分开计数（治理层 summary 口径）。
    /// 加载中 empty 含未返回源，只在非加载态展示 userNotice/空态文案。
    private var aggregateSummary: AggregateSearchSummary {
        let hit = visibleGroups.count
        let failed = min(failedSourceCount, aggregateTotalSources)
        return AggregateSearchSummary(
            totalSources: aggregateTotalSources,
            hitSources: hit,
            emptySources: max(aggregateTotalSources - hit - failed, 0),
            failedSources: failed,
            cardCount: aggregateCards.count)
    }

    /// 增量合并：以当前可见分组（到达序）为批次喂治理层 merge，
    /// 入口按既有 SourceHealthTracker 健康分排序（record 已在每轮搜索
    /// 回写并落盘，本接线只读桥接，不新增探测），再 stabilize 卡序。
    /// 调用点与 groups 赋值点一一对应（首批/批量合入/收尾/缓存恢复/
    /// 上拉合入/源集合变化裁剪），不在 body 渲染期重算。
    private func refreshAggregateCards() {
        let visible = visibleGroups
        var health: [UUID: SourceHealth] = [:]
        for group in visible {
            if let snapshot = SourceHealthTracker.shared.sourceHealth(for: group.source.id) {
                health[group.source.id] = snapshot
            }
        }
        let batches = visible.map { group in
            SourceSearchBatch(sourceId: group.source.id,
                              sourceName: group.source.name,
                              outcome: .hits(group.items),
                              sourceOrder: group.source.order)
        }
        let merged = AggregateSearchGovernor.merge(batches: batches, health: health).cards
        aggregateCards = AggregateSearchGovernor.stabilize(
            cards: merged, previousOrder: aggregateCardOrder)
        aggregateCardOrder = aggregateCards.map(\.dedupKey)
    }

    /// 跨模式点按分流：短剧形态进短剧形态（带历史续播），
    /// 影视形态进影视详情。判定与徽标共用隔离策略，不串扰。
    private func openItem(_ item: MediaItem, source: SourceConfig) {
        if ShortDramaIsolationPolicy.isShortDramaForm(item: item,
                                                     source: source) {
            shortTarget = ShortDramaModeTarget.make(
                item: item, source: source,
                history: store.historyRecord(itemId: item.id,
                                             sourceId: source.id))
        } else {
            detailTarget = DetailTarget(item: item, sourceId: source.id)
        }
    }

    private func openAggregateEntry(_ entry: AggregatedSearchCard.Entry) {
        if let source = store.source(byId: entry.sourceId) {
            openItem(entry.item, source: source)
        } else {
            detailTarget = DetailTarget(item: entry.item,
                                        sourceId: entry.sourceId)
        }
    }

    var body: some View {
        Group {
            if embedded {
                contentView
            } else {
                // 根页恢复底栏只挂 Tab 根形态；embedded 推入版不挂，
                // 免得在二级页 onAppear 时误清 dock 隐藏 token。
                NavigationStack { contentView.mmShowTabBar() }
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
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .navigationBarHidden(!embedded)
            .navigationTitle(embedded ? "搜索" : "")
            .toolbarBackground(embedded ? .visible : .hidden, for: .navigationBar)
            .mmPageBackground()
            .mmAnimation(MMDesign.Motion.spring, value: scope)
            .mmAnimation(MMDesign.Motion.fade, value: isLoading)
            .mmAnimation(MMDesign.Motion.spring, value: hasSearchedSingle)
            .mmAnimation(MMDesign.Motion.spring, value: hasSearchedAggregate)
            .mmAnimation(MMDesign.Motion.spring, value: visibleResults.isEmpty)
            .onChange(of: scope) { _ in handleScopeChange() }
            .onChange(of: currentSourceIdentity) { _ in handleCurrentSourceChange() }
            .onChange(of: searchableSetFingerprint) { newFingerprint in
                handleSearchableSetChange(newFingerprint)
            }
            .task {
                if keyword.isEmpty, !initialKeyword.isEmpty {
                    keyword = initialKeyword
                    triggerSearch()
                }
            }
            .task {
                if AcceptanceMode.scenario == "search" { await runAcceptanceSearch() }
            }
            .onSubmit(of: .search) {
                triggerSearch()
            }
            .alert("出错了", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .background {
                NavigationLink(isActive: Binding(get: { detailTarget != nil }, set: { if !$0 { detailTarget = nil } })) {
                    if let target = detailTarget, let source = store.source(byId: target.sourceId) {
                        DetailView(item: target.item, source: source)
                    } else {
                        EmptyStateView(title: "源已删除", message: "这个条目所属的源已不存在，重新搜索试试。", systemImage: "antenna.radiowaves.left.and.right.slash")
                    }
                } label: { EmptyView() }.hidden()
            }
            .fullScreenCover(item: $shortTarget) { target in
                ShortDramaModeCover(target: target)
            }
            .confirmationDialog(sourcePickerCard?.title ?? "选择来源",
                                isPresented: Binding(
                                    get: { sourcePickerCard != nil },
                                    set: { if !$0 { sourcePickerCard = nil } }),
                                titleVisibility: .visible) {
                ForEach(sourcePickerCard?.entries ?? []) { entry in
                    Button(entryPickerLabel(entry)) {
                        openAggregateEntry(entry)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("同一部剧在多个源都有，选一个打开。")
            }
    }

    /// 玻璃搜索框（自绘，替代 searchable 导航抽屉，避免导航高度变化抖动）。
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundColor(MMDesign.textSecondary)
                .accessibilityHidden(true)
            TextField("输入关键词", text: $keyword)
                .font(.subheadline)
                .foregroundColor(MMDesign.textPrimary)
                .submitLabel(.search)
                .onSubmit { triggerSearch() }
                .accessibilityLabel("搜索关键词")
                .accessibilityHint(scope == 1 ? "在全部源中搜索" : "在当前源中搜索")
            if !keyword.isEmpty {
                Button { clearSearch() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.headline)
                        .foregroundColor(MMDesign.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("清空搜索关键词")
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, keyword.isEmpty ? 18 : 4)
        .frame(minHeight: 50)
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
                                .font(.footnote.weight(.medium))
                                .accessibilityHidden(true)
                        }
                        Text(aiLoading ? "AI 理解中…" : "AI 理解这句话")
                            .font(.footnote.weight(.semibold))
                    }
                    .foregroundColor(MMDesign.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .mmGlass(radius: 22)
                    .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .disabled(aiLoading || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                .opacity(keyword.trimmingCharacters(in: .whitespaces).isEmpty ? 0.45 : 1)
                .accessibilityLabel(aiLoading ? "AI 正在理解搜索内容" : "用 AI 理解这句话")
                .accessibilityHint("把自然语言描述转换成可搜索的关键词")
                Text("如：想看诺兰那种烧脑的")
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if !aiKeywords.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(aiKeywords, id: \.self) { word in
                            MMChip(title: word, isSelected: keyword == word) {
                                keyword = word
                                triggerSearch()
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
            aiKeywords = try await AsyncTimeout.run(seconds: 20) {
                try await AIService.interpretSearch(query)
            }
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
        } else if scope == 1 {
            if hasSearchedAggregate {
                aggregateContent
            } else {
                EmptyStateView(title: "聚合搜索",
                               message: "输入片名关键词开始搜索。",
                               systemImage: "magnifyingglass")
            }
        } else if hasSearchedSingle {
            singleContent
        } else {
            EmptyStateView(title: "搜索\(store.currentSource?.name ?? "")",
                           message: "输入片名关键词开始搜索。",
                           systemImage: "magnifyingglass")
        }
    }

    @ViewBuilder
    private var singleContent: some View {
        if isLoading && visibleResults.isEmpty {
            LoadingView(message: "搜索中…")
                .transition(.mmStateSwap)
        } else if let singleFailure, visibleResults.isEmpty {
            EmptyStateView(title: "搜索失败",
                           message: singleFailure,
                           systemImage: "wifi.exclamationmark",
                           actionTitle: "重试") {
                triggerSearch()
            }
            .transition(.mmStateSwap)
        } else if visibleResults.isEmpty {
            EmptyStateView(title: "没有找到结果",
                           message: "换个关键词，或切到全部源试试。",
                           systemImage: "film")
        } else if let source = resultsSource {
            ScrollView {
                LazyVStack(spacing: Theme.spacingM) {
                    // 跨模式搜索不排除短剧：徽标明示形态，点按按
                    // 形态分流（短剧进短剧形态、影视进详情），
                    // 故不用 MediaGrid 的统一详情 NavigationLink。
                    LazyVGrid(columns: Array(
                        repeating: GridItem(.flexible(),
                                            spacing: MMDesign.Space.grid),
                        count: horizontalSizeClass == .regular ? 5 : 3),
                              spacing: 20) {
                        ForEach(visibleResults) { item in
                            let isShort = ShortDramaIsolationPolicy
                                .isShortDramaForm(item: item, source: source)
                            Button {
                                openItem(item, source: source)
                            } label: {
                                MediaCard(item: item, isShortDrama: isShort)
                            }
                            .buttonStyle(MMPressStyle(scale: 0.97))
                            .accessibilityHint(isShort ? "打开短剧"
                                                       : "打开详情")
                        }
                    }
                    .padding(.horizontal, MMDesign.Space.page)
                    MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                                     hasMore: hasMore,
                                     loadFailed: loadMoreFailed) {
                        Task { await loadMore() }
                    }
                }
                .padding(.top, Theme.spacingS)
                .padding(.bottom, embedded ? MMDesign.Layout.sheetBottomInset : MMDesign.Layout.pageBottomInset)
            }
            .refreshable { await search() }
        }
    }

    @ViewBuilder
    private var aggregateContent: some View {
        if let aggregateFailure, aggregateCards.isEmpty, !isLoading {
            EmptyStateView(title: "搜索失败",
                           message: aggregateFailure,
                           systemImage: "wifi.exclamationmark",
                           actionTitle: "重试") {
                triggerSearch(forceRefresh: true)
            }
            .transition(.mmStateSwap)
        } else if aggregateCards.isEmpty && !isLoading {
            // 真空态与部分失败分开文案：有源无响应时明示，不误读为全网无此片。
            EmptyStateView(title: "没有找到结果",
                           message: aggregateSummary.failedSources > 0
                               ? "\(aggregateSummary.failedSources) 个源无响应，其余源没有找到结果，换个关键词再试。"
                               : "换个关键词试试。",
                           systemImage: "film")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.spacingL) {
                    if isLoading {
                        HStack(spacing: Theme.spacingS) {
                            ProgressView()
                            Text("正在搜索 \(aggregateTotalSources) 个源…已出 \(aggregateCards.count) 条")
                                .font(.caption)
                                .foregroundColor(MMDesign.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("正在搜索 \(aggregateTotalSources) 个源，已出 \(aggregateCards.count) 条结果")
                        }
                        .padding(.horizontal, Theme.spacingL)
                    } else if let notice = aggregateSummary.userNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundColor(MMDesign.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Theme.spacingL)
                    }
                    LazyVGrid(columns: Array(
                        repeating: GridItem(.flexible(), spacing: MMDesign.Space.grid),
                        count: horizontalSizeClass == .regular ? 5 : 3),
                              spacing: 20) {
                        ForEach(aggregateCards) { card in
                            aggregateCardView(card)
                        }
                    }
                    .padding(.horizontal, MMDesign.Space.page)
                    if !isLoading {
                        MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                                         hasMore: aggregateHasMore,
                                         loadFailed: loadMoreFailed) {
                            Task { await loadMoreAggregate() }
                        }
                    }
                }
                .padding(.top, Theme.spacingM)
                .padding(.bottom, embedded ? MMDesign.Layout.sheetBottomInset : MMDesign.Layout.pageBottomInset)
            }
            .refreshable { await search(forceRefresh: true) }
        }
    }

    /// 聚合卡：同名多源只出一张。点卡进健康最优入口（preferredEntry），
    /// 右上角「N 个源」角标点开选源（同源多入口也在选源列表内区分）。
    private func aggregateCardView(_ card: AggregatedSearchCard) -> some View {
        let preferred = card.preferredEntry
        var displayItem = preferred?.item ?? MediaItem(id: card.dedupKey, title: card.title)
        if displayItem.posterURL == nil { displayItem.posterURL = card.posterURL }
        if displayItem.year == nil { displayItem.year = card.year }
        let sourceCount = Set(card.entries.map(\.sourceId)).count
        // 徽标跟随点按实际打开的入口（preferredEntry）：同名卡
        // 在别的源是短剧、在首选源是影视时不误标，选源列表内
        // 逐入口明示形态（见 entryPickerLabel）。
        let preferredIsShort = preferred.map { entry in
            ShortDramaIsolationPolicy.isShortDramaForm(
                item: entry.item,
                source: store.source(byId: entry.sourceId))
        } ?? false
        return ZStack(alignment: .topTrailing) {
            Button {
                if let preferred { openAggregateEntry(preferred) }
            } label: {
                MediaCard(item: displayItem, isShortDrama: preferredIsShort)
            }
            .buttonStyle(MMPressStyle(scale: 0.97))
            .accessibilityLabel(aggregateAccessibilityLabel(
                card: card, item: displayItem, sourceCount: sourceCount,
                isShortDrama: preferredIsShort))
            .accessibilityHint(preferredIsShort ? "打开短剧" : "打开详情")
            if card.entries.count > 1 {
                Button {
                    sourcePickerCard = card
                } label: {
                    Text(sourceCount > 1 ? "\(sourceCount) 个源" : "\(card.entries.count) 条")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(minHeight: 22)
                        .background(MMDesign.bgCard.opacity(0.96), in: Capsule())
                        .overlay(Capsule().stroke(MMDesign.hairline, lineWidth: 0.5))
                        .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MMPressStyle())
                .padding(2)
                .accessibilityLabel("选择来源，共 \(card.entries.count) 个入口")
                .accessibilityHint("同一部剧在多个源都有，打开来源列表")
            }
        }
    }

    private func aggregateAccessibilityLabel(card: AggregatedSearchCard,
                                             item: MediaItem,
                                             sourceCount: Int,
                                             isShortDrama: Bool) -> String {
        var parts = [isShortDrama ? "短剧" : nil, card.title]
            .compactMap { $0 }
        parts += [item.year, item.area, item.typeName, item.remarks]
            .compactMap { $0 }.filter { !$0.isEmpty }
        if sourceCount > 1 {
            parts.append("\(sourceCount) 个源")
        } else if card.entries.count > 1 {
            parts.append("\(card.entries.count) 条入口")
        }
        return parts.joined(separator: "，")
    }

    private func entryPickerLabel(_ entry: AggregatedSearchCard.Entry) -> String {
        let isShort = ShortDramaIsolationPolicy.isShortDramaForm(
            item: entry.item, source: store.source(byId: entry.sourceId))
        var parts = [entry.sourceName]
        if isShort { parts.append("短剧") }
        if let remarks = entry.item.remarks, !remarks.isEmpty {
            parts.append(remarks)
        }
        return parts.joined(separator: " · ")
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    // MARK: - 复验收驱动（-MMAcceptance search，无参数不动作）
    /// 路径3：单源搜索（加载中不假空态）→ 上拉中切源（不串源/无旧残留）
    /// → 新源结果 → 正常上拉翻页。
    @MainActor
    private func runAcceptanceSearch() async {
        func state() -> [String: String] {
            ["scope": "\(scope)", "isLoading": "\(isLoading)",
             "hasSearchedSingle": "\(hasSearchedSingle)",
             "visible": "\(visibleResults.count)",
             "resultsRaw": "\(results.count)",
             "page": "\(page)", "hasMore": "\(hasMore)",
             "isLoadingMore": "\(isLoadingMore)",
             "failure": singleFailure ?? "",
             "current": store.currentSource?.name ?? "none",
             "stampCurrent": "\(singleStampIsCurrent(resultsStamp))",
             "firstTitle": visibleResults.first?.title ?? ""]
        }
        let original = store.currentSource
        AcceptanceMode.report("searchStart", [
            "sources": store.sources.map(\.name).joined(separator: ","),
            "searchable": "\(searchableSources.count)",
            "current": original?.name ?? "none"])
        scope = 0
        keyword = AcceptanceMode.arg("-MMSearchKeyword") ?? "云"
        await AcceptanceMode.sleep(0.3)
        triggerSearch()
        // 加载中即时快照：isLoading 且未 hasSearched → UI 应为加载态非空态。
        AcceptanceMode.report("searchLoading", state())
        _ = await AcceptanceMode.waitUntil(timeout: 90) { !isLoading }
        AcceptanceMode.report("searchDone", state())
        guard let original,
              let other = store.sources.first(where: {
                  $0.id != original.id && $0.enabled && $0.isEngineReady
              }) else {
            AcceptanceMode.report("searchDoneAll", ["note": "无第二源，跳过切源"])
            return
        }
        if hasMore {
            // 上拉在飞时切源：旧上拉结果绝不串入新源列表。
            let moreTask = Task { await loadMore() }
            await AcceptanceMode.sleep(0.4)
            AcceptanceMode.report("loadMoreInFlight", state())
            store.currentSourceId = other.id
            await AcceptanceMode.sleep(0.5)
            AcceptanceMode.report("afterSwitchMidLoadMore", state())
            await moreTask.value
            AcceptanceMode.report("loadMoreSettledAfterSwitch", state())
        } else {
            store.currentSourceId = other.id
            await AcceptanceMode.sleep(0.5)
            AcceptanceMode.report("afterSwitch", state())
        }
        _ = await AcceptanceMode.waitUntil(timeout: 90) { !isLoading }
        await AcceptanceMode.sleep(0.5)
        AcceptanceMode.report("switchSearchDone", state())
        if hasMore {
            await loadMore()
            AcceptanceMode.report("loadMoreDone", state())
        } else {
            AcceptanceMode.report("loadMoreDone", ["note": "新源无更多页"])
        }
        store.currentSourceId = original.id
        AcceptanceMode.report("searchDoneAll")
    }

    private func triggerSearch(forceRefresh: Bool = false) {
        activeSearchTask?.cancel()
        activeSearchTask = Task { await search(forceRefresh: forceRefresh) }
    }

    private func clearSearch() {
        activeSearchTask?.cancel()
        activeSearchTask = nil
        searchGeneration += 1
        loadMoreToken += 1
        isLoading = false
        isLoadingMore = false
        loadMoreFailed = false
        keyword = ""
        aiKeywords = []
        resetSingle()
        resetAggregate()
    }

    /// 源管理启用/停用/增删源后同步聚合戳并裁剪失效分组，避免上拉加载更多静默失灵。
    private func handleSearchableSetChange(_ newFingerprint: String) {
        guard hasSearchedAggregate, !aggregateKeyword.isEmpty else { return }
        groups = visibleGroups
        refreshAggregateCards()
        aggregateStamp = AggregateStamp(keyword: aggregateKeyword,
                                        setFingerprint: newFingerprint)
        if scope == 1, !isLoading, groups.isEmpty,
           keyword.trimmingCharacters(in: .whitespacesAndNewlines) == aggregateKeyword {
            triggerSearch(forceRefresh: true)
        }
    }

    private func resetSingle() {
        results = []
        page = 1
        hasMore = false
        hasSearchedSingle = false
        singleFailure = nil
        singleKeyword = ""
        resultsStamp = nil
    }

    private func resetAggregate() {
        groups = []
        aggregateCards = []
        aggregateCardOrder = []
        aggregateTotalSources = 0
        aggregatePage = 1
        aggregateHasMore = false
        failedSourceCount = 0
        hasSearchedAggregate = false
        aggregateFailure = nil
        aggregateKeyword = ""
        aggregateStamp = nil
    }

    /// 切 scope：目标 scope 已有同关键词+同上下文的结果/失败态则保留，
    /// 否则有关键词就重搜、无关键词就重置为初始态——不再显示假空态。
    /// 同时取消在飞搜索/上拉并推进代际，旧 scope 结果晚到不串入。
    private func handleScopeChange() {
        activeSearchTask?.cancel()
        searchGeneration += 1
        isLoading = false
        loadMoreToken += 1
        isLoadingMore = false
        loadMoreFailed = false
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if scope == 1 {
            let valid = hasSearchedAggregate
                && aggregateKeyword == trimmed
                && aggregateStamp == AggregateStamp(keyword: trimmed,
                                                   setFingerprint: searchableSetFingerprint)
            if valid { return }
            if trimmed.isEmpty {
                resetAggregate()
            } else {
                triggerSearch()
            }
        } else {
            let valid = hasSearchedSingle
                && singleKeyword == trimmed
                && singleStampIsCurrent(resultsStamp)
                && resultsStamp?.keyword == trimmed
            if valid { return }
            if trimmed.isEmpty {
                resetSingle()
            } else {
                triggerSearch()
            }
        }
    }

    /// 当前源切换/改配：单源结果戳立即失效。已用当前关键词搜过则
    /// 按新源重搜，未搜过则重置单源态（聚合靠集合指纹在切 scope 时校验）。
    private func handleCurrentSourceChange() {
        // 聚合 scope 不受当前源影响（集合变化靠指纹在切 scope 时校验），
        // 只失效单源结果，不取消在飞的聚合搜索/上拉。
        guard scope == 0 else {
            resetSingle()
            return
        }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldResearch = hasSearchedSingle
            && !trimmed.isEmpty && singleKeyword == trimmed
        activeSearchTask?.cancel()
        searchGeneration += 1
        loadMoreToken += 1
        isLoadingMore = false
        loadMoreFailed = false
        isLoading = false
        resetSingle()
        if shouldResearch {
            triggerSearch()
        }
    }

    private func search(forceRefresh: Bool = false) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // 空关键词提交：重置当前 scope，不留旧结果冒充。
            if scope == 1 { resetAggregate() } else { resetSingle() }
            return
        }
        searchGeneration += 1
        if scope == 1 {
            await aggregateSearch(keyword: trimmed, forceRefresh: forceRefresh)
        } else {
            await singleSearch(keyword: trimmed)
        }
    }

    private func singleSearch(keyword trimmed: String) async {
        let generation = searchGeneration
        let source = store.currentSource
        let stamp = SingleStamp(sourceId: source?.id,
                                fingerprint: source?.configFingerprint,
                                keyword: trimmed)
        // 换词/换源/改配先清屏：旧结果不冒充新搜索；同上下文刷新保留旧结果。
        if resultsStamp != stamp {
            results = []
            page = 1
            hasMore = false
        }
        resultsStamp = stamp
        singleKeyword = trimmed
        hasSearchedSingle = true
        singleFailure = nil
        loadMoreFailed = false
        guard let source else {
            results = []
            hasMore = false
            singleFailure = "还没有可用的当前源，先添加或启用一个源再搜索。"
            return
        }
        isLoading = true
        defer { if generation == searchGeneration { isLoading = false } }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let items = try await Self.searchWithTimeout(source: source, keyword: trimmed, page: 1, timeoutSeconds: 10)
            guard generation == searchGeneration, !Task.isCancelled,
                  scope == 0, resultsStamp == stamp,
                  singleStampIsCurrent(stamp) else { return }
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: !items.isEmpty)
            results = Self.dedupe(items)
            page = 1
            hasMore = !results.isEmpty
            singleFailure = nil
            AppLogger.shared.log("SEARCH", "源 \(source.name) 搜索「\(trimmed)」: \(results.count) 条 \(Int(elapsed))ms")
        } catch {
            guard generation == searchGeneration, !Task.isCancelled,
                  scope == 0, resultsStamp == stamp else { return }
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000, succeeded: false)
            results = []
            hasMore = false
            // 失败单独态带重试，不弹 alert、不伪装成「没有找到结果」。
            singleFailure = error.localizedDescription
            AppLogger.shared.log("SEARCH", "搜索「\(trimmed)」失败: \(error.localizedDescription)")
        }
    }

    /// 聚合搜索（智能分层竞速 + 并发闸门 + 可真退出硬超时 + 180ms 批量合入 UI）：
    /// 1. 按 SourceHealthTracker 历史延迟与引擎速度排序，快源优先调度，首批结果百毫秒级出屏；
    /// 2. 滑动窗口总并发上限 8（CSP 串行不挤爆线程、避免耗尽 GCD 64 线程池）；
    /// 3. 单源 8 秒真正可退出的硬超时（不再被不可取消的底层任务拖到 30s）。
    private func aggregateSearch(keyword trimmed: String, forceRefresh: Bool = false) async {
        let rawSources = searchableSources
        let generation = searchGeneration
        let stamp = AggregateStamp(keyword: trimmed,
                                   setFingerprint: searchableSetFingerprint)
        aggregateStamp = stamp
        aggregateKeyword = trimmed
        hasSearchedAggregate = true
        aggregateFailure = nil
        guard !rawSources.isEmpty else {
            // 无可搜索源也是失败单独态，不留假空态/不弹 alert。
            groups = []
            aggregateTotalSources = 0
            refreshAggregateCards()
            aggregateHasMore = false
            failedSourceCount = 0
            aggregateFailure = "没有可搜索的源（引擎待接入的源不参与聚合搜索）。"
            isLoading = false
            return
        }
        // 一次性预取排序分，避免比较器内 O(S log S) 次反复加锁计算。
        let ordered = rawSources.enumerated()
            .map { ($0.offset, $0.element, SourceHealthTracker.shared.searchPriorityScore(for: $0.element)) }
            .sorted { $0.2 < $1.2 }
            .map { ($0.0, $0.1) }

        let cacheKey = "agg#\(trimmed.lowercased())#\(stamp.setFingerprint)"
        if !forceRefresh,
           case .fresh(let cached) = LocalCache.shared.lookup(namespace: "search", key: cacheKey, as: [CachedSearchGroup].self, readDisk: false) {
            let restored = cached.compactMap { entry -> SearchGroup? in
                guard let src = store.source(byId: entry.sourceId), !entry.items.isEmpty else { return nil }
                return SearchGroup(source: src, sourceFingerprint: store.fingerprint(for: src), items: entry.items)
            }
            if !restored.isEmpty {
                groups = restored
                aggregateTotalSources = restored.count
                failedSourceCount = 0
                refreshAggregateCards()
                aggregatePage = 1
                aggregateHasMore = true
                aggregateFailure = nil
                isLoading = false
                return
            }
        }

        isLoading = true
        groups = []
        aggregateTotalSources = rawSources.count
        failedSourceCount = 0
        refreshAggregateCards()
        aggregatePage = 1
        aggregateHasMore = false
        loadMoreFailed = false
        defer { if generation == searchGeneration { isLoading = false } }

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
                    let fp = store.fingerprint(for: source)
                    group.addTask {
                        if Task.isCancelled { return (origIndex, nil, false) }
                        let t0 = CFAbsoluteTimeGetCurrent()
                        do {
                            let items = try await Self.searchWithTimeout(source: source, keyword: trimmed, page: 1, timeoutSeconds: 8)
                            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                            let deduped = Self.dedupe(items)
                            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: !deduped.isEmpty)
                            return (origIndex, deduped.isEmpty ? nil : SearchGroup(source: source, sourceFingerprint: fp, items: deduped), false)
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
                if Task.isCancelled || generation != searchGeneration
                    || scope != 1 || aggregateStamp != stamp {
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
                    refreshAggregateCards()
                    lastFlush = now
                    pendingUIUpdate = false
                }
                enqueueNext()
            }
        }

        guard generation == searchGeneration, !Task.isCancelled,
              scope == 1, aggregateStamp == stamp else { return }
        groups = collected.map { $0.1 }
        failedSourceCount = failures
        refreshAggregateCards()
        aggregateHasMore = !groups.isEmpty
        // 全部源失败 = 失败单独态；部分失败保留结果 + 失败计数横幅；
        // 全部无结果（无失败）才是真空态。
        aggregateFailure = groups.isEmpty && failures >= rawSources.count
            ? "\(rawSources.count) 个源全部搜索失败或超时，检查网络后重试。"
            : nil
        if !groups.isEmpty {
            let cachedPayload = groups.map { CachedSearchGroup(sourceId: $0.source.id, items: $0.items) }
            LocalCache.shared.store(cachedPayload, namespace: "search", key: cacheKey, ttl: 300, staleTTL: 300, persistToDisk: false)
        }
        let total = groups.reduce(0) { $0 + $1.items.count }
        AppLogger.shared.log("SEARCH", "聚合搜索「\(trimmed)」: \(rawSources.count) 源, 命中 \(groups.count) 源共 \(total) 条, 聚合卡 \(aggregateCards.count) 张, 失败 \(failedSourceCount) 源")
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

    /// 单源上拉：捕获关键词+来源戳+代际，旧实现只认 searchedKeyword，
    /// 切源/换词/切 scope 后旧页仍追加到新列表（串源）。现每页返回后
    /// 校验代际+scope+戳+当前源，任一变化整页丢弃、不误置失败态。
    private func loadMore() async {
        guard scope == 0, let stamp = resultsStamp,
              stamp.keyword == singleKeyword, !singleKeyword.isEmpty,
              singleStampIsCurrent(stamp),
              let source = store.currentSource,
              hasMore, !isLoading, !isLoadingMore else { return }
        let trimmed = singleKeyword
        let generation = searchGeneration
        loadMoreToken += 1
        let token = loadMoreToken
        isLoadingMore = true
        loadMoreFailed = false
        defer { if token == loadMoreToken { isLoadingMore = false } }
        func stillCurrent() -> Bool {
            generation == searchGeneration && scope == 0
                && resultsStamp == stamp && singleStampIsCurrent(stamp)
        }
        // 整页重复不误判到底：推进页码连试最多 3 页，源站真空页才到底。
        for _ in 0..<3 {
            do {
                // 单源上拉 15s 超时：此前无超时，源站挂起上拉永转。
                let more = try await Self.searchWithTimeout(
                    source: source, keyword: trimmed, page: page + 1,
                    timeoutSeconds: 15)
                guard stillCurrent() else { return }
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
                guard stillCurrent() else { return }
                loadMoreFailed = true
                AppLogger.shared.log("SEARCH", "搜索加载更多失败: \(error.localizedDescription)")
                return
            }
        }
        // 连试 3 页全重复：判定到底，防页脚无限续触发。
        guard stillCurrent() else { return }
        hasMore = false
    }

    /// 聚合搜索上拉：各命中源并发翻下一页，去重追加到各自分组；
    /// 任一源有新增则还有下一页，全部空/重复才到底。捕获代际+聚合戳，
    /// 切 scope/换词/源集合变化后旧页整批丢弃，不串入新分组。
    private func loadMoreAggregate() async {
        guard scope == 1, let stamp = aggregateStamp,
              stamp.keyword == aggregateKeyword, !aggregateKeyword.isEmpty,
              stamp.setFingerprint == searchableSetFingerprint,
              aggregateHasMore, !isLoading, !isLoadingMore else { return }
        let trimmed = aggregateKeyword
        let generation = searchGeneration
        loadMoreToken += 1
        let token = loadMoreToken
        isLoadingMore = true
        loadMoreFailed = false
        defer { if token == loadMoreToken { isLoadingMore = false } }
        func stillCurrent() -> Bool {
            generation == searchGeneration && scope == 1
                && aggregateStamp == stamp
                && stamp.setFingerprint == searchableSetFingerprint
        }
        let nextPage = aggregatePage + 1
        let current = visibleGroups
        var anyFresh = false
        var anyError = false
        var workingGroups = groups
        var pendingBatch = false
        var lastFlush = CFAbsoluteTimeGetCurrent()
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
                guard stillCurrent() else {
                    group.cancelAll()
                    break
                }
                enqueue()
                if failed { anyError = true; continue }
                guard let idx = workingGroups.firstIndex(where: { $0.source.id == sourceId }),
                      let currentSrc = store.source(byId: sourceId),
                      store.fingerprint(for: currentSrc) == workingGroups[idx].sourceFingerprint else { continue }
                let existing = Set(workingGroups[idx].items.map { $0.id })
                let fresh = Self.dedupe(fetched).filter { !existing.contains($0.id) }
                if !fresh.isEmpty {
                    workingGroups[idx].items.append(contentsOf: fresh)
                    anyFresh = true
                    pendingBatch = true
                }
                let now = CFAbsoluteTimeGetCurrent()
                if pendingBatch && now - lastFlush >= 0.18 {
                    groups = workingGroups
                    refreshAggregateCards()
                    lastFlush = now
                    pendingBatch = false
                }
            }
        }
        guard stillCurrent() else { return }
        if pendingBatch {
            groups = workingGroups
            refreshAggregateCards()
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
