import SwiftUI
import UIKit

/// 聚合搜索进度/收尾纯逻辑（Blind Press S1/T3，2026-12-25）。
///
/// 根因：单源 8s 硬超时本身有界，但 106 源 ÷ 并发 8 = 14 波，
/// 全挂时总时长上限约 112s；UI 又只报「正在搜索 N 个源…已出 X 条」，
/// 不报已完成源数、收尾后无失败时连横幅都不出（userNotice=nil），
/// 用户在 26s 时无从判断是卡死还是在推进。故三件套一起修：
/// ①搜索中明示已完成/总源数；②整轮总时限封顶，尾部慢源/未轮到
/// 的源计入无响应收尾，不无限挂；③收尾必有完成态文案（含无响应数）。
enum AggregateSearchProgress {
    /// 单源硬超时（秒）：与既有口径一致，不因总时限放宽。
    static let perSourceTimeoutSeconds: TimeInterval = 8
    /// 滑动窗口并发上限（CSP 串行/线程池约束，既有口径）。
    static let maxConcurrent = 8
    /// 整轮总时限（秒）：快源按健康分优先调度，20s 后尾部多为
    /// 挂起/极慢源，继续等只拖完成态；截断源计无响应、不记健康失败
    /// （没轮到/没给满单源时限，不因此扣源的健康分）。
    static let overallDeadlineSeconds: TimeInterval = 20
    /// 距总时限不足此秒数不再新启源（启了也几乎必超时，白发请求）。
    static let minStartWindowSeconds: TimeInterval = 1

    /// 无总时限时的理论最长总时长：ceil(源数/并发) × 单源超时。
    /// 106 源 = 14 波 × 8s = 112s——S1「26s 还在搜」的来源。
    static func worstCaseSeconds(totalSources: Int,
                                 maxConcurrent: Int = maxConcurrent,
                                 perSourceTimeout: TimeInterval = perSourceTimeoutSeconds) -> TimeInterval {
        guard totalSources > 0, maxConcurrent > 0 else { return 0 }
        let waves = (totalSources + maxConcurrent - 1) / maxConcurrent
        return TimeInterval(waves) * perSourceTimeout
    }

    /// 新启一个源时给它的有效超时：min(单源上限, 距总时限剩余)；
    /// 剩余不足 minStartWindow 时返回 nil = 不再启动，计无响应收尾。
    /// 这样在飞源最迟在总时限时刻返回，整轮必然有界收尾。
    static func effectiveTimeout(remainingSeconds: TimeInterval,
                                 perSourceTimeout: TimeInterval = perSourceTimeoutSeconds) -> TimeInterval? {
        guard remainingSeconds >= minStartWindowSeconds else { return nil }
        return min(perSourceTimeout, remainingSeconds)
    }

    /// 是否被总时限截断（有效超时 < 单源上限）：截断超时不记健康失败。
    static func isDeadlineTruncated(effectiveTimeout: TimeInterval,
                                    perSourceTimeout: TimeInterval = perSourceTimeoutSeconds) -> Bool {
        effectiveTimeout < perSourceTimeout
    }

    static func searchingText(completedSources: Int, totalSources: Int,
                              cardCount: Int) -> String {
        let completed = min(max(completedSources, 0), max(totalSources, 0))
        return "正在搜索 \(totalSources) 个源…已完成 \(completed)/\(totalSources)，已出 \(cardCount) 条"
    }

    /// 完成态文案分主次：主信息「已搜完 N 个源，共 X 条」，
    /// 无响应数降为次要信息弱化展示（数据不删，VoiceOver 仍读全句）；
    /// failedSources 含失败、单源超时与总时限未轮到的源。
    static func finishedTextParts(totalSources: Int, cardCount: Int,
                                  failedSources: Int)
        -> (primary: String, secondary: String?) {
        let failed = min(max(failedSources, 0), max(totalSources, 0))
        let primary = "已搜完 \(totalSources) 个源，共 \(cardCount) 条"
        return (primary, failed > 0 ? "\(failed) 个源无响应" : nil)
    }

    /// 完成态全句（无障碍播报与既有口径）：由主次两段拼回，不丢无响应数。
    static func finishedText(totalSources: Int, cardCount: Int,
                             failedSources: Int) -> String {
        let parts = finishedTextParts(totalSources: totalSources,
                                      cardCount: cardCount,
                                      failedSources: failedSources)
        guard let secondary = parts.secondary else { return parts.primary }
        return "\(parts.primary)，\(secondary)"
    }

    /// 收尾真空态文案（无结果）：与完成态同口径，不误读为还在搜。
    static func finishedEmptyText(totalSources: Int, failedSources: Int) -> String {
        let failed = min(max(failedSources, 0), max(totalSources, 0))
        if failed > 0 {
            return "已搜完 \(totalSources) 个源，\(failed) 个源无响应，其余源没有找到结果，换个关键词再试。"
        }
        return "已搜完 \(totalSources) 个源，没有找到结果，换个关键词试试。"
    }

    /// 空关键词判定（T3）：纯空白与空串同等对待，提交给明确反馈。
    static func isEmptyKeyword(_ keyword: String) -> Bool {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static let emptyKeywordHint = "请输入关键词再搜索"
}

/// 搜索提交纯逻辑（Blind Press 复按 2026-12-25：第一次回车不搜，2/2；
/// 第三轮复按仍 2/2，临时诊断实证根因）。

/// 诊断证据（idb 硬件回车，模拟器中文拼音键盘）：primaryLanguage
/// =zh-Hans，英文词 "batman" 全程 marked text（拼音组字，候选条
/// 「把它/把他」），pressesBegan 收到回车 keyCode 40、文本框实值
/// 正确，但旧策略把 zh 当组字语言不拦截，第一次回车被 IME 拿去
/// 提交组字串（editingChanged marked true→false），shouldReturn
/// 不发；第二次回车才搜。英文预测候选同理。空提交无组字，
/// 第一次回车 shouldReturn 正常发、提示正常（诊断复现）。
///
/// 修法：搜索框里回车语义就是「搜当前实值」，任何语言都接管——
/// 先 unmarkText 提交组字串（与 IME 第一次回车提交的正是同一串
/// 字母/假名，不改用户输入），再以实值触发搜索。中文合同不破：
/// 选候选（空格/数字/点选）上屏汉字不经回车，照常；汉字上屏后
/// 回车搜汉字。真机软件键盘走 shouldReturn，另加
/// shouldChangeCharactersIn 换行兜底。空提交同路出提示。
enum SearchSubmitPolicy {
    /// 同次回车多路触发（硬件截获/delegate/祖先 onSubmit）的去重窗。
    static let dedupWindowSeconds: TimeInterval = 0.4

    /// 组字输入法语言：回车先提交组字串是系统合同，不拦截。
    static func isCompositionLanguage(_ primaryLanguage: String?) -> Bool {
        guard let language = primaryLanguage?.lowercased(),
              !language.isEmpty else { return false }
        return ["zh", "ja", "ko"].contains {
            language == $0 || language.hasPrefix($0 + "-")
                || language.hasPrefix($0 + "_")
        }
    }

    /// 硬件回车是否由搜索框直接接管提交：恒接管。中文拼音下
    /// 英文词是 marked text，旧「组字语言不截」正是第一次回车
    /// 被吞的根因；接管时 unmarkText 提交的组字串与 IME 提交
    /// 一致，只是顺带触发搜索。primaryLanguage 保留作诊断口径。
    static func shouldInterceptHardwareReturn(primaryLanguage: String?) -> Bool {
        _ = primaryLanguage
        return true
    }

    /// 去重判定：窗内同关键词的重复触发只处理第一次；
    /// 换词或超窗的回车永远处理，不吞用户真提交。
    static func shouldProcessSubmit(now: TimeInterval,
                                    lastSubmitAt: TimeInterval,
                                    keyword: String,
                                    lastKeyword: String) -> Bool {
        !(now - lastSubmitAt < dedupWindowSeconds && lastKeyword == keyword)
    }
}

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
    /// 本轮参与聚合的源总数（summary 分母；缓存恢复时为当轮源总数）。
    @State private var aggregateTotalSources = 0
    /// 本轮已返回（命中/空/失败/超时）的源数：搜索中进度分子，
    /// 收尾时 = 总源数（含总时限未轮到而计无响应的源）。
    @State private var aggregateCompletedSources = 0
    /// 本轮是否已收尾：true 时顶部必出完成态文案（含无响应数），
    /// 与「还在搜」严格区分；新一轮搜索开始即清。
    @State private var aggregateFinished = false
    /// 空关键词提交反馈（T3）：提示胶囊显隐 + 搜索框抖动位移 + 焦点。
    @State private var showEmptyKeywordHint = false
    @State private var searchFieldShake: CGFloat = 0
    @State private var emptyHintTask: Task<Void, Never>? = nil
    /// 提交去重：硬件截获/delegate/祖先 onSubmit 可能同一次回车
    /// 多路触发，0.4s 内同关键词只处理一次（SearchSubmitPolicy）。
    @State private var lastSubmitAt: CFAbsoluteTime = 0
    @State private var lastSubmitKeyword = ""
    /// 焦点与 UIKit 搜索框双向同步（空提交回焦、点按聚焦）。
    @State private var searchFieldFocused = false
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
                if showEmptyKeywordHint {
                    emptyKeywordHintView
                        .transition(.mmFloatUp)
                }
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
                submitSearch()
            }
            .onChange(of: keyword) { newValue in
                // 开始输入即撤空词提示，不留过期反馈。
                if !AggregateSearchProgress.isEmptyKeyword(newValue),
                   showEmptyKeywordHint {
                    emptyHintTask?.cancel()
                    withMMAnimation(MMDesign.Motion.fade) {
                        showEmptyKeywordHint = false
                    }
                }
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
            // UIKit 桥接搜索框：SwiftUI TextField + autocorrectionDisabled
            // 关不掉硬件键盘预测候选条，第一次回车被候选接受吞掉
            // （复按 2/2）。桥接层关预测 traits + 硬件回车截获 +
            // delegate 提交，见 SearchSubmitPolicy。
            SearchKeywordField(
                text: $keyword,
                isFocused: $searchFieldFocused,
                placeholder: "输入关键词",
                accessibilityHintText: scope == 1 ? "在全部源中搜索" : "在当前源中搜索",
                onSubmit: { submitSearch(submittedText: $0) })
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
        .contentShape(Rectangle())
        .onTapGesture { searchFieldFocused = true }
        .mmGlass(radius: 25)
        .offset(x: searchFieldShake)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 4)
    }

    /// 空关键词提交提示（T3）：玻璃胶囊与搜索框同材质，黑白灰无彩色；
    /// 2.5s 自动撤，开始输入立即撤（onChange），VoiceOver 同步播报。
    private var emptyKeywordHintView: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle")
                .font(.footnote.weight(.medium))
                .accessibilityHidden(true)
            Text(AggregateSearchProgress.emptyKeywordHint)
                .font(.footnote.weight(.medium))
        }
        .foregroundColor(MMDesign.textPrimary)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .mmGlass(radius: 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 8)
        .accessibilityLabel(AggregateSearchProgress.emptyKeywordHint)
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
                        ForEach(Array(zip(MediaItemDedup.renderKeys(MediaItemDedup.unique(visibleResults)), MediaItemDedup.unique(visibleResults))), id: \.0) { _, item in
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
            // 真空态与部分失败分开文案：有源无响应时明示，不误读为全网无此片；
            // 已收尾时带「已搜完 N 个源」完成态，不误读为还在搜（S1）。
            EmptyStateView(title: "没有找到结果",
                           message: aggregateFinished
                               ? AggregateSearchProgress.finishedEmptyText(
                                   totalSources: aggregateTotalSources,
                                   failedSources: aggregateSummary.failedSources)
                               : (aggregateSummary.failedSources > 0
                                   ? "\(aggregateSummary.failedSources) 个源无响应，其余源没有找到结果，换个关键词再试。"
                                   : "换个关键词试试。"),
                           systemImage: "film")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.spacingL) {
                    if isLoading {
                        HStack(spacing: Theme.spacingS) {
                            ProgressView()
                            Text(AggregateSearchProgress.searchingText(
                                completedSources: aggregateCompletedSources,
                                totalSources: aggregateTotalSources,
                                cardCount: aggregateCards.count))
                                .font(.caption)
                                .foregroundColor(MMDesign.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(AggregateSearchProgress.searchingText(
                                    completedSources: aggregateCompletedSources,
                                    totalSources: aggregateTotalSources,
                                    cardCount: aggregateCards.count))
                        }
                        .padding(.horizontal, Theme.spacingL)
                    } else if aggregateFinished {
                        // 完成态必出（含无响应数），不再只在部分失败时
                        // 靠 userNotice 出横幅、无失败时无声收尾（S1）。
                        // 无响应数降次要：小一号、更淡，主信息先读；
                        // 数据不删，VoiceOver 仍播全句。
                        let parts = AggregateSearchProgress.finishedTextParts(
                            totalSources: aggregateTotalSources,
                            cardCount: aggregateCards.count,
                            failedSources: aggregateSummary.failedSources)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(parts.primary)
                                .font(.caption.weight(.medium))
                                .foregroundColor(MMDesign.textSecondary)
                            if let secondary = parts.secondary {
                                Text("· \(secondary)")
                                    .font(.caption2)
                                    .foregroundColor(
                                        MMDesign.textSecondary.opacity(0.72))
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.spacingL)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(AggregateSearchProgress.finishedText(
                            totalSources: aggregateTotalSources,
                            cardCount: aggregateCards.count,
                            failedSources: aggregateSummary.failedSources))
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

    /// 用户回车提交入口（与程序化 triggerSearch 分开）：空关键词
    /// 不再静默重置零反馈（T3），给提示胶囊+抖动+焦点回搜索框；
    /// 非空走正常搜索。submittedText 为回车瞬间文本框实值（候选
    /// 提交后可能与绑定值差一拍），以它为准并回写绑定；
    /// 多路同次触发按 SearchSubmitPolicy 去重。
    private func submitSearch(submittedText: String? = nil) {
        let effectiveKeyword = submittedText ?? keyword
        let now = CFAbsoluteTimeGetCurrent()
        guard SearchSubmitPolicy.shouldProcessSubmit(
            now: now, lastSubmitAt: lastSubmitAt,
            keyword: effectiveKeyword,
            lastKeyword: lastSubmitKeyword) else { return }
        lastSubmitAt = now
        lastSubmitKeyword = effectiveKeyword
        if keyword != effectiveKeyword { keyword = effectiveKeyword }
        guard AggregateSearchProgress.isEmptyKeyword(effectiveKeyword) else {
            triggerSearch()
            return
        }
        // 空提交仍清当前 scope 旧结果（不留旧结果冒充），并取消在飞搜索。
        activeSearchTask?.cancel()
        activeSearchTask = nil
        searchGeneration += 1
        loadMoreToken += 1
        isLoading = false
        isLoadingMore = false
        loadMoreFailed = false
        if scope == 1 { resetAggregate() } else { resetSingle() }
        showEmptyKeywordFeedback()
    }

    private func showEmptyKeywordFeedback() {
        searchFieldFocused = true
        UIAccessibility.post(notification: .announcement,
                             argument: AggregateSearchProgress.emptyKeywordHint)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        withMMAnimation(MMDesign.Motion.fade) { showEmptyKeywordHint = true }
        emptyHintTask?.cancel()
        emptyHintTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            withMMAnimation(MMDesign.Motion.fade) {
                showEmptyKeywordHint = false
            }
        }
        // 抖动：Reduce Motion 时只留提示胶囊，不做位移。
        guard !MMDesign.Motion.reduceMotion else { return }
        Task { @MainActor in
            for offset in [-8.0, 8.0, -5.0, 5.0, 0.0] as [CGFloat] {
                withAnimation(.easeInOut(duration: 0.05)) {
                    searchFieldShake = offset
                }
                try? await Task.sleep(nanoseconds: 55_000_000)
            }
            searchFieldShake = 0
        }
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
        aggregateCompletedSources = 0
        aggregateFinished = false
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
    /// 3. 单源 8 秒真正可退出的硬超时（不再被不可取消的底层任务拖到 30s）；
    /// 4. 整轮总时限 20s 封顶（S1）：无此封顶时 106 源全挂上限约 112s，
    ///    尾部源有效超时被剩余时间截断、未轮到的源计无响应，整轮必收尾
    ///    并出完成态；截断/未轮到不记健康失败（没给满单源时限）。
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
            aggregateCompletedSources = 0
            aggregateFinished = true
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
                // 缓存是上一轮搜完全部源的结果：分母用当轮源总数，
                // 完成态「已搜完 N 个源」才不缩水成命中源数。
                aggregateTotalSources = rawSources.count
                aggregateCompletedSources = rawSources.count
                aggregateFinished = true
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
        aggregateCompletedSources = 0
        aggregateFinished = false
        failedSourceCount = 0
        refreshAggregateCards()
        aggregatePage = 1
        aggregateHasMore = false
        loadMoreFailed = false
        defer { if generation == searchGeneration { isLoading = false } }

        let maxConcurrent = AggregateSearchProgress.maxConcurrent
        let deadline = CFAbsoluteTimeGetCurrent()
            + AggregateSearchProgress.overallDeadlineSeconds
        var collected: [(Int, SearchGroup)] = []
        var failures = 0
        var completed = 0
        var started = 0
        var lastFlush = CFAbsoluteTimeGetCurrent()
        var pendingUIUpdate = false

        await withTaskGroup(of: (Int, SearchGroup?, Bool).self) { group in
            var nextIdx = 0
            func enqueueNext() {
                guard nextIdx < ordered.count else { return }
                // 总时限封顶：剩余不足 1s 不再新启，未轮到的源在
                // 收尾时计无响应；在飞源有效超时已被剩余时间截断，
                // 最迟总时限时刻返回，整轮必然有界（S1）。
                let remaining = deadline - CFAbsoluteTimeGetCurrent()
                guard let effectiveTimeout = AggregateSearchProgress
                    .effectiveTimeout(remainingSeconds: remaining)
                else { return }
                let (origIndex, source) = ordered[nextIdx]
                nextIdx += 1
                started += 1
                let fp = store.fingerprint(for: source)
                let truncated = AggregateSearchProgress
                    .isDeadlineTruncated(effectiveTimeout: effectiveTimeout)
                group.addTask {
                    if Task.isCancelled { return (origIndex, nil, false) }
                    let t0 = CFAbsoluteTimeGetCurrent()
                    do {
                        let items = try await Self.searchWithTimeout(source: source, keyword: trimmed, page: 1, timeoutSeconds: effectiveTimeout)
                        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                        let deduped = Self.dedupe(items)
                        SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: !deduped.isEmpty)
                        return (origIndex, deduped.isEmpty ? nil : SearchGroup(source: source, sourceFingerprint: fp, items: deduped), false)
                    } catch {
                        // 被总时限截断的超时不记健康失败：没给满单源
                        // 时限，扣分会误伤排在尾部的源。
                        if !truncated {
                            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsed, succeeded: false)
                        }
                        return (origIndex, nil, true)
                    }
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
                completed += 1
                if let result {
                    collected.append((index, result))
                    pendingUIUpdate = true
                } else if failed {
                    failures += 1
                }
                let now = CFAbsoluteTimeGetCurrent()
                // 首批立即出屏，后续每 180ms 批量刷新一次，杜绝高频
                // 整页重排；无命中（空/失败）返回也刷进度分子，
                // 尾部全失败时「已完成 x/N」不冻结（S1）。
                if (pendingUIUpdate && collected.count == 1)
                    || now - lastFlush >= 0.18 {
                    if pendingUIUpdate {
                        groups = collected.map { $0.1 }
                        refreshAggregateCards()
                        pendingUIUpdate = false
                    }
                    failedSourceCount = failures
                    aggregateCompletedSources = completed
                    lastFlush = now
                }
                enqueueNext()
            }
        }

        guard generation == searchGeneration, !Task.isCancelled,
              scope == 1, aggregateStamp == stamp else { return }
        // 总时限未轮到的源计无响应收尾（不记健康失败，见上）；
        // 已完成数补满总源数，完成态文案含此无响应数。
        let unstarted = max(ordered.count - started, 0)
        failures += unstarted
        groups = collected.map { $0.1 }
        failedSourceCount = failures
        aggregateCompletedSources = rawSources.count
        aggregateFinished = true
        refreshAggregateCards()
        aggregateHasMore = !groups.isEmpty
        // 全部源失败 = 失败单独态；部分失败保留结果 + 失败计数横幅；
        // 全部无结果（无失败）才是真空态。
        aggregateFailure = groups.isEmpty && failures >= rawSources.count
            ? "已搜完 \(rawSources.count) 个源，全部搜索失败或超时，检查网络后重试。"
            : nil
        if !groups.isEmpty {
            let cachedPayload = groups.map { CachedSearchGroup(sourceId: $0.source.id, items: $0.items) }
            LocalCache.shared.store(cachedPayload, namespace: "search", key: cacheKey, ttl: 300, staleTTL: 300, persistToDisk: false)
        }
        let total = groups.reduce(0) { $0 + $1.items.count }
        AppLogger.shared.log("SEARCH", "聚合搜索「\(trimmed)」: \(rawSources.count) 源, 命中 \(groups.count) 源共 \(total) 条, 聚合卡 \(aggregateCards.count) 张, 失败 \(failedSourceCount) 源, 总时限未轮到 \(unstarted) 源, 已收尾")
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

// MARK: - UIKit 搜索框桥接（第一次回车必须搜，见 SearchSubmitPolicy）

/// 硬件回车先于候选条截获的 UITextField：marked text（英文预测
/// 或中文拼音组字）存在时系统把第一次回车拿去提交组字串、
/// shouldReturn 不发；此处先 unmarkText 提交同一串文本，再直接
/// 回调提交并吞掉该按键，第一次回车必搜。
private final class SearchUITextField: UITextField {
    var onHardwareReturn: ((SearchUITextField) -> Void)?

    /// 第二道截获：keyCommands 优先于系统行为（wantsPriority），
    /// pressesBegan 若被候选条抢先时由此兜底；与 pressesBegan
    /// 同次双触发由提交去重吸收。任何语言都挂（见策略注释）。
    override var keyCommands: [UIKeyCommand]? {
        guard SearchSubmitPolicy.shouldInterceptHardwareReturn(
            primaryLanguage: textInputMode?.primaryLanguage)
        else { return nil }
        let command = UIKeyCommand(title: "搜索", image: nil,
                                   action: #selector(handleHardwareReturn),
                                   input: "\r", modifierFlags: [],
                                   propertyList: nil)
        command.wantsPriorityOverSystemBehavior = true
        return [command]
    }

    @objc private func handleHardwareReturn() {
        unmarkText()
        onHardwareReturn?(self)
    }

    override func pressesBegan(_ presses: Set<UIPress>,
                               with event: UIPressesEvent?) {
        if let key = presses.first?.key,
           key.keyCode == .keyboardReturnOrEnter
               || key.keyCode == .keypadEnter,
           SearchSubmitPolicy.shouldInterceptHardwareReturn(
               primaryLanguage: textInputMode?.primaryLanguage) {
            unmarkText()
            onHardwareReturn?(self)
            return
        }
        super.pressesBegan(presses, with: event)
    }
}

/// 搜索关键词输入框（D4 玻璃胶囊内的裸文本框，外壳由 SearchView 画）。
/// traits 全关预测/纠正/拼写/大写：片名不需要，预测条还会吞回车；
/// return 键为「搜索」且空文本也可按（enablesReturnKeyAutomatically
/// 关，空提交要给提示而不是按键灰掉零反馈）；光标色走墨色无蓝紫。
private struct SearchKeywordField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String
    var accessibilityHintText: String
    var onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> SearchUITextField {
        let field = SearchUITextField()
        field.delegate = context.coordinator
        field.font = .preferredFont(forTextStyle: .subheadline)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = UIColor(MMDesign.textPrimary)
        field.tintColor = UIColor(MMDesign.textPrimary)
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.autocapitalizationType = .none
        field.returnKeyType = .search
        field.enablesReturnKeyAutomatically = false
        field.clearButtonMode = .never
        field.accessibilityLabel = "搜索关键词"
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow,
                                                      for: .horizontal)
        field.addTarget(context.coordinator,
                        action: #selector(Coordinator.editingChanged(_:)),
                        for: .editingChanged)
        let coordinator = context.coordinator
        field.onHardwareReturn = { [weak coordinator] field in
            coordinator?.hardwareReturn(field)
        }
        return field
    }

    func updateUIView(_ field: SearchUITextField, context: Context) {
        context.coordinator.parent = self
        // 组字中不回写绑定值，避免打断 marked text；外部赋值
        // （AI chips/清空/初始词）在非组字时同步进文本框。
        if field.text != text, field.markedTextRange == nil {
            field.text = text
        }
        field.accessibilityHint = accessibilityHintText
        field.textColor = UIColor(MMDesign.textPrimary)
        field.tintColor = UIColor(MMDesign.textPrimary)
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: UIColor(MMDesign.textSecondary)
                    .withAlphaComponent(0.7),
                .font: UIFont.preferredFont(forTextStyle: .subheadline),
            ])
        // 焦点同步延后一拍并复查绑定：点按聚焦时 didBegin 与
        // updateUIView 的先后不确定，复查防误 resign 把键盘收掉。
        if isFocused, !field.isFirstResponder {
            DispatchQueue.main.async { [weak field] in
                if self.isFocused { field?.becomeFirstResponder() }
            }
        } else if !isFocused, field.isFirstResponder {
            DispatchQueue.main.async { [weak field] in
                if !self.isFocused { field?.resignFirstResponder() }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiView: SearchUITextField,
                      context: Context) -> CGSize? {
        let intrinsic = uiView.intrinsicContentSize
        return CGSize(width: proposal.width ?? intrinsic.width,
                      height: max(intrinsic.height, 24))
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: SearchKeywordField

        init(parent: SearchKeywordField) {
            self.parent = parent
        }

        @objc func editingChanged(_ field: UITextField) {
            let value = field.text ?? ""
            if parent.text != value { parent.text = value }
        }

        /// 硬件回车截获路径：先同步实值再提交，提交以实值为准。
        func hardwareReturn(_ field: SearchUITextField) {
            submit(field)
        }

        /// 软件键盘「搜索」键：提交且不收键盘（与既有行为一致，
        /// 结果出来后可直接改词再搜）；return false 防默认换行处理。
        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            submit(field)
            return false
        }

        /// 换行插入兜底：个别输入法/键盘把回车以 "\n" 插入而非
        /// shouldReturn 时同样提交，不让换行进关键词；与 shouldReturn
        /// 同次双触发由提交去重吸收。
        func textField(_ field: UITextField,
                       shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            if string == "\n" || string == "\r" {
                field.unmarkText()
                submit(field)
                return false
            }
            return true
        }

        private func submit(_ field: UITextField) {
            let value = field.text ?? ""
            if parent.text != value { parent.text = value }
            parent.onSubmit(value)
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            syncFocus(true)
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            syncFocus(false)
        }

        private func syncFocus(_ focused: Bool) {
            guard parent.isFocused != focused else { return }
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = focused
            }
        }
    }
}
