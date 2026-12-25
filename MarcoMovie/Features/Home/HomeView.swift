import SwiftUI
import UIKit

/// 首页下拉刷新反馈态（Blind Press 复按 2026-12-25）：旧浮层挂在
/// ScrollView 上 + glassEffect 压海报，截图 39/44 里与 Hero 类型行
/// 重叠、faint 无字。改为挂 NavigationStack 顶部（安全区下沿，
/// 避开 Hero 底部类型行）、实心墨色胶囊白/黑字，Hero 贴顶不变。
enum HomeRefreshFeedback: Equatable {
    case refreshing
    case done
    case failed

    var text: String {
        switch self {
        case .refreshing: return "正在刷新"
        case .done: return "已刷新"
        case .failed: return "刷新失败，先看现在的"
        }
    }
}

/// Hero 文案去重纯逻辑：源数据常把类型重复塞进 meta 与标签串
/// （如 meta「电视剧」+ 标签串再来「电视剧」，或「剧情·剧情」），
/// 展示层按序去重、标签串再剔除已在 meta 行出现的词；
/// 描述是散文（非短标签串）时原样保留，不动正文。
enum HeroTextPolicy {
    /// meta 行（年·地区·类型）：去空白、去空、按序去重。
    static func dedupedParts(_ parts: [String?]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for part in parts {
            let value = (part ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            result.append(value)
        }
        return result
    }

    /// 「国产剧 / 连续剧 / 剧情 / …」式标签串去重并剔除 meta 已有词；
    /// 不是短标签串（无斜杠/词太长/词太少）按散文原样返回。
    /// 全部被剔除时返回空串，调用方整行隐藏。
    static func dedupedTagDescription(_ description: String,
                                      excluding excluded: [String] = []) -> String {
        let trimmed = description
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("/") else { return description }
        let tokens = trimmed.split(separator: "/").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard tokens.count >= 3,
              tokens.allSatisfy({ !$0.isEmpty && $0.count <= 12 })
        else { return description }
        var seen = Set(excluded
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })
        var result: [String] = []
        for token in tokens where seen.insert(token).inserted {
            result.append(token)
        }
        return result.joined(separator: " / ")
    }
}

/// 首页与分类数据二级 SWR 缓存（内存 + 磁盘快照）：
/// 切源、切分类、冷启动 1 帧内瞬出上次内容，过期数据在后台静默刷新。
final class HomeDataCache {
    static let shared = HomeDataCache()

    struct HomeSnapshot: Codable {
        var categories: [MediaCategory]
        var items: [MediaItem]
    }

    var sourceId: UUID?
    /// 内存快照的配置指纹：源 id 相同但配置已改时快照作废。
    var fingerprint: String?
    var categories: [MediaCategory] = []
    var items: [MediaItem] = []

    func matches(_ source: SourceConfig) -> Bool {
        sourceId == source.id && fingerprint == source.configFingerprint
    }

    // 缓存键 = 源 id + 配置指纹（+ 分类）：配置被编辑/订阅刷新改掉后
    // 旧缓存键自然失效，不会把旧配置内容冒充新配置展示（旧键只有 id）。
    private func homeKey(_ source: SourceConfig) -> String {
        "\(source.id.uuidString)#\(source.configFingerprint)"
    }

    func lookupHome(source: SourceConfig) -> CacheLookup<HomeSnapshot> {
        LocalCache.shared.lookup(namespace: "home", key: homeKey(source), as: HomeSnapshot.self)
    }

    func storeHome(source: SourceConfig, categories: [MediaCategory], items: [MediaItem]) {
        self.sourceId = source.id
        self.fingerprint = source.configFingerprint
        self.categories = categories
        self.items = items
        LocalCache.shared.store(
            HomeSnapshot(categories: categories, items: items),
            namespace: "home",
            key: homeKey(source),
            ttl: 300,
            staleTTL: 86400 * 7
        )
    }

    func lookupCategory(source: SourceConfig, categoryId: String) -> CacheLookup<[MediaItem]> {
        LocalCache.shared.lookup(namespace: "category",
                                 key: "\(homeKey(source))#\(categoryId)",
                                 as: [MediaItem].self)
    }

    func lookupCategoryAsync(source: SourceConfig, categoryId: String) async -> CacheLookup<[MediaItem]> {
        await LocalCache.shared.lookupAsync(namespace: "category",
                                            key: "\(homeKey(source))#\(categoryId)",
                                            as: [MediaItem].self)
    }

    func storeCategory(source: SourceConfig, categoryId: String, items: [MediaItem]) {
        LocalCache.shared.store(
            items,
            namespace: "category",
            key: "\(homeKey(source))#\(categoryId)",
            ttl: 180,
            staleTTL: 86400
        )
    }
}

/// 首页：当前源分类横滑 + 海报网格 + 下拉刷新；无源时引导添加。
struct HomeView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.mmOpenHistory) private var openHistory
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .body) private var continueCardWidth: CGFloat = 312

    @State private var categories: [MediaCategory]
    @State private var homeItems: [MediaItem]
    @State private var items: [MediaItem]
    @State private var selectedCategoryId: String? = nil // nil = 推荐
    @State private var isLoading = false
    @State private var hasLoaded: Bool
    @State private var errorMessage: String? = nil
    @State private var clipboardURL: String? = nil
    @State private var showImport = false
    @State private var isImportingClipboard = false
    @State private var showAIRecommend = false
    @State private var showSourceSwitcher = false
    /// 记录 init() 同步命中缓存结果，供首轮 .task 跳过重复盘查与重复覆写 11 个 @State。
    @State private var initialSeedSourceIdentity: String?
    @State private var initialSeedFresh: Bool
    @State private var initialSeedStale: Bool
    @State private var categoryPage = 1
    @State private var categoryHasMore = false
    @State private var isLoadingMore = false
    /// 推荐模式翻页：home 接口无分页，用首个分类续页喂「为你挑的」海报墙。
    @State private var recommendPage = 0
    @State private var categoryTask: Task<Void, Never>? = nil
    @State private var recommendHasMore = true
    @State private var loadMoreFailed = false
    /// 条目来源戳：MediaItem 本身不带来源，在屏条目必须与戳绑定——
    /// 戳 = 源 id + 配置指纹 + 分类（nil=推荐）。渲染只认戳与当前
    /// 上下文一致的条目，旧源/旧分类/旧配置内容一律不上屏、不串片。
    private struct ContentStamp: Equatable {
        let sourceId: UUID
        let fingerprint: String
        let categoryId: String?
    }
    @State private var homeStamp: ContentStamp?
    @State private var itemsStamp: ContentStamp?
    /// 加载代际：切源/切分类/刷新/回推荐都推进，旧请求与旧上拉
    /// 晚到时凭代际+戳双校验丢弃，不覆盖新上下文。
    @State private var loadGeneration = 0
    /// 上拉令牌：旧上拉结束时不误清新上拉的 isLoadingMore。
    @State private var loadMoreToken = 0
    /// 加载失败单独态（与「暂无内容」空态区分，带重试）。
    @State private var loadFailure: String? = nil
    /// 下拉刷新可见反馈（复按：Hero 贴顶时系统刷新指示被
    /// 压住、内容不变时用户以为没触发）。刷新真走网络
    /// （force），此处明示进行中/完成/失败，自动消失。
    @State private var refreshFeedback: HomeRefreshFeedback? = nil
    @State private var lastReloadFailed = false
    /// 接着看点按目标：主页历史已过滤短剧条目，只进影视详情。
    @State private var continueDetailTarget: ContinueDetailTarget?

    private struct ContinueDetailTarget: Identifiable {
        let item: MediaItem
        let source: SourceConfig
        var id: String { "\(source.id.uuidString)|\(item.id)" }
    }

    /// 组装冷启动首屏可见海报顺序：Hero 首图置顶（第 0 帧同步直出），其后为接着看与前 12 张海报卡。
    private static func firstScreenPosterURLs(homeItems: [MediaItem], history: [HistoryRecord]) -> [String?] {
        var urls: [String?] = []
        urls.reserveCapacity(18)
        if let heroFirst = homeItems.first(where: { PosterView.normalizedURL($0.posterURL) != nil }) {
            urls.append(heroFirst.posterURL)
        }
        for record in history.prefix(3) {
            urls.append(record.item.posterURL)
        }
        for item in homeItems.prefix(15) {
            urls.append(item.posterURL)
        }
        return urls
    }

    /// 主页历史展示口径：源已删的记录不展示，短剧历史不展示
    /// （数据不删，短剧 Tab 追剧/历史总页仍可见；判定见
    /// ShortDramaIsolationPolicy.homeHistoryEntries）。海报预取
    /// 与接着看共用，避免为不上屏的短剧卡预水合。
    private static func homeHistoryEntries(
        from store: AppStore
    ) -> [(record: HistoryRecord, source: SourceConfig)] {
        ShortDramaIsolationPolicy.homeHistoryEntries(
            store.history.compactMap { record in
                store.source(byId: record.sourceId).map { (record, $0) }
            })
    }

    private static func homeHistoryRecords(from store: AppStore)
        -> [HistoryRecord] {
        homeHistoryEntries(from: store).map(\.record)
    }

    /// 冷启动首帧同步命中二级缓存：避免第 0 帧先画问候头、第 1 帧再切 Hero 造成整页跳变/重叠。
    init() {
        let cache = HomeDataCache.shared
        let appStore = AppStore.shared
        if let source = appStore.currentSource {
            let fp = appStore.fingerprint(for: source)
            let identity = "\(source.id.uuidString)#\(fp)"
            let stampValue = ContentStamp(sourceId: source.id,
                                          fingerprint: fp,
                                          categoryId: nil)
            if cache.matches(source), !cache.items.isEmpty {
                let lookup = cache.lookupHome(source: source)
                let isFresh: Bool
                if case .fresh = lookup { isFresh = true } else { isFresh = false }
                // 资源隔离：旧缓存可能含短剧分类/条目，上屏前过滤
                // （首页剧集模式不混短剧，见 ShortDramaIsolationPolicy）。
                let seedCategories = ShortDramaIsolationPolicy
                    .homeCategories(cache.categories, source: source)
                let seedItems = ShortDramaIsolationPolicy
                    .homeItems(cache.items, source: source)
                PosterImageLoader.shared.prehydrateVisibleFromDisk(
                    urls: Self.firstScreenPosterURLs(homeItems: seedItems, history: Self.homeHistoryRecords(from: appStore)),
                    maxPixel: 480,
                    syncCount: 2
                )
                _categories = State(initialValue: seedCategories)
                _homeItems = State(initialValue: seedItems)
                _items = State(initialValue: seedItems)
                _homeStamp = State(initialValue: stampValue)
                _itemsStamp = State(initialValue: stampValue)
                _hasLoaded = State(initialValue: true)
                _initialSeedSourceIdentity = State(initialValue: identity)
                _initialSeedFresh = State(initialValue: isFresh)
                _initialSeedStale = State(initialValue: !isFresh)
                return
            }
            let lookup = cache.lookupHome(source: source)
            if let snap = lookup.value, !snap.items.isEmpty {
                let isFresh: Bool
                if case .fresh = lookup { isFresh = true } else { isFresh = false }
                let seedCategories = ShortDramaIsolationPolicy
                    .homeCategories(snap.categories, source: source)
                let seedItems = ShortDramaIsolationPolicy
                    .homeItems(snap.items, source: source)
                cache.sourceId = source.id
                cache.fingerprint = fp
                cache.categories = seedCategories
                cache.items = seedItems
                PosterImageLoader.shared.prehydrateVisibleFromDisk(
                    urls: Self.firstScreenPosterURLs(homeItems: seedItems, history: Self.homeHistoryRecords(from: appStore)),
                    maxPixel: 480,
                    syncCount: 2
                )
                _categories = State(initialValue: seedCategories)
                _homeItems = State(initialValue: seedItems)
                _items = State(initialValue: seedItems)
                _homeStamp = State(initialValue: stampValue)
                _itemsStamp = State(initialValue: stampValue)
                _hasLoaded = State(initialValue: true)
                _initialSeedSourceIdentity = State(initialValue: identity)
                _initialSeedFresh = State(initialValue: isFresh)
                _initialSeedStale = State(initialValue: !isFresh)
                return
            }
            _categories = State(initialValue: [])
            _homeItems = State(initialValue: [])
            _items = State(initialValue: [])
            _homeStamp = State(initialValue: nil)
            _itemsStamp = State(initialValue: nil)
            _hasLoaded = State(initialValue: false)
            _initialSeedSourceIdentity = State(initialValue: identity)
            _initialSeedFresh = State(initialValue: false)
            _initialSeedStale = State(initialValue: false)
            return
        }
        _categories = State(initialValue: [])
        _homeItems = State(initialValue: [])
        _items = State(initialValue: [])
        _homeStamp = State(initialValue: nil)
        _itemsStamp = State(initialValue: nil)
        _hasLoaded = State(initialValue: true)
        _initialSeedSourceIdentity = State(initialValue: nil)
        _initialSeedFresh = State(initialValue: false)
        _initialSeedStale = State(initialValue: false)
    }

    private func stamp(for source: SourceConfig, categoryId: String?) -> ContentStamp {
        ContentStamp(sourceId: source.id,
                     fingerprint: store.fingerprint(for: source),
                     categoryId: categoryId)
    }

    /// 当前上下文戳（当前源 + 当前分类选择）。
    private var currentStamp: ContentStamp? {
        store.currentSource.map { stamp(for: $0, categoryId: selectedCategoryId) }
    }

    private var homeStampIsCurrent: Bool {
        guard let homeStamp, let source = store.currentSource else { return false }
        return homeStamp == stamp(for: source, categoryId: nil)
    }

    /// 只展示戳与当前上下文一致的条目；不一致即视为无内容（骨架/空态）。
    private var visibleItems: [MediaItem] {
        itemsStamp != nil && itemsStamp == currentStamp ? items : []
    }

    private var visibleHomeItems: [MediaItem] {
        homeStampIsCurrent ? homeItems : []
    }

    private var visibleCategories: [MediaCategory] {
        homeStampIsCurrent ? categories : []
    }

    /// 条目戳对应的源（点开详情用戳源，不用可能已切换的当前源）。
    private var itemsSource: SourceConfig? {
        itemsStamp.flatMap { store.source(byId: $0.sourceId) } ?? store.currentSource
    }

    private var homeSource: SourceConfig? {
        homeStamp.flatMap { store.source(byId: $0.sourceId) } ?? store.currentSource
    }

    /// 源身份（id + 配置指纹）：切源或改配都触发 restore+reload。
    private var sourceIdentity: String {
        guard let source = store.currentSource else { return "none" }
        return "\(source.id.uuidString)#\(store.fingerprint(for: source))"
    }

    private func isStillCurrent(_ source: SourceConfig) -> Bool {
        guard let current = store.currentSource else { return false }
        return current.id == source.id
            && store.fingerprint(for: current) == store.fingerprint(for: source)
    }

    /// 切上下文（切源/改配/切分类/刷新）重置上拉态：旧上拉在飞时
    /// isLoadingMore 若不重置，新上下文上拉被 guard 挡死、页脚
    /// 假转圈，直到旧请求回来（无超时时可无限挂）。推进令牌使
    /// 旧上拉结束时不误清新上拉状态。
    private func resetLoadMore() {
        loadMoreToken += 1
        isLoadingMore = false
        loadMoreFailed = false
    }

    private func clearContent() {
        resetLoadMore()
        categories = []
        homeItems = []
        items = []
        homeStamp = nil
        itemsStamp = nil
        selectedCategoryId = nil
        categoryPage = 1
        categoryHasMore = false
        recommendPage = 0
        recommendHasMore = true
        loadMoreFailed = false
    }

    var body: some View {
        // 单次 body 内只计算一次派生切片，避免重复 O(N) 过滤和多次 URL 归一化。
        let currentHeroItems = heroItems
        let showHero = store.currentSource != nil && !currentHeroItems.isEmpty
        let historyEntries = validHistory
        let activeItems = visibleItems
        // 资源隔离后首页条目已排除短剧形态，徽标判定只作漏网
        // 明示兜底（判定见 ShortDramaIsolationPolicy）。
        let activeCategoryName = visibleCategories
            .first(where: { $0.id == selectedCategoryId })?.name
        return NavigationStack {
            ScrollView(showsIndicators: false) {
                // LazyVStack：滚过 Hero 时自动触发 HeroCarouselView.onDisappear 停表，
                // 底部 MMLoadMoreFooter 仅在接近底部时实例化（彻底消除每帧 GeometryReader）。
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showHero {
                        HeroCarouselView(items: currentHeroItems, source: homeSource)
                    } else {
                        greetingHeader
                    }
                    if AIService.isEnabled {
                        aiEntry
                            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                    }
                    if !historyEntries.isEmpty {
                        historyHeader
                            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        continueRow(entries: historyEntries)
                            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                    }
                    if store.currentSource == nil {
                        // 无源空状态对齐安卓：文案 + 导入入口 + 推荐榜单
                        VStack(alignment: .leading, spacing: 0) {
                            Text(store.allSourcesDisabled
                                 ? "所有源都已停用，启用任意一个源后即可继续观看"
                                 : "尚未导入片源配置，可先导入订阅源或查看推荐榜单")
                                .font(.subheadline)
                                .foregroundColor(MMDesign.textSecondary)
                                .padding(.horizontal, MMDesign.Space.page)
                                .padding(.top, 28)
                            if clipboardURL != nil {
                                clipboardBanner
                                    .transition(.mmFloatUp)
                                    .padding(.horizontal, MMDesign.Space.page)
                                    .padding(.top, 16)
                            }
                            if store.allSourcesDisabled {
                                NavigationLink { SourceListView() } label: {
                                    Text("去启用源")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(MMDesign.onInk)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 28)
                                        .padding(.vertical, 10)
                                        .frame(minHeight: 54)
                                        .background(MMDesign.ink, in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(MMPressStyle(scale: 0.98))
                                .padding(.horizontal, MMDesign.Space.page)
                                .padding(.top, 16)
                                .accessibilityHint("打开源管理启用一个源")
                            }
                            Button { showImport = true } label: {
                                Text("导入订阅源")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(MMDesign.onInk)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 28)
                                    .padding(.vertical, 10)
                                    .frame(minHeight: 54)
                                    .background(MMDesign.ink, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(MMPressStyle(scale: 0.98))
                            .padding(.horizontal, MMDesign.Space.page)
                            .padding(.top, 16)
                        }
                        .mmAnimation(MMDesign.Motion.spring, value: clipboardURL)
                        .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                        HomeRecommendationsView { showImport = true }
                            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                    } else {
                        // 首页不再展示媒体库区块（用户要求去掉）；
                        // 网盘/媒体库账号入口保留在「我的-网盘与媒体库」，账号数据不动。
                        feedHeader
                            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        categoryBar
                            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                        Group {
                            if (isLoading || !hasLoaded) && activeItems.isEmpty {
                                MMSkeletonGrid().mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth).padding(.top, 18)
                            } else if activeItems.isEmpty, let loadFailure {
                                EmptyStateView(title: "加载失败",
                                               message: loadFailure,
                                               systemImage: "wifi.exclamationmark",
                                               actionTitle: "重试") {
                                    Task { await retryLoad() }
                                }
                                .frame(minHeight: 300)
                            } else if activeItems.isEmpty,
                                      ShortDramaIsolationPolicy
                                        .isDedicatedShortDramaSource(store.currentSource) {
                                // 专用短剧源整源隔离出首页：明示去向，
                                // 不假装无内容（首页剧集/短剧 Tab 分工）。
                                EmptyStateView(title: "这是短剧源",
                                               message: "首页是剧集模式，短剧请到第二个 Tab 观看；也可切换到其它源看影视剧。",
                                               systemImage: "rectangle.stack.badge.play")
                                    .frame(minHeight: 300)
                            } else if activeItems.isEmpty {
                                EmptyStateView(title: "暂无内容",
                                               message: "当前源没有返回条目，下拉刷新重试。",
                                               systemImage: "film")
                                    .frame(minHeight: 300)
                            } else if let source = itemsSource {
                                MediaGrid(items: activeItems, isShortDrama: { item in
                                    ShortDramaIsolationPolicy.isShortDramaForm(
                                        item: item, source: source,
                                        categoryName: activeCategoryName)
                                }) { item in
                                    DetailView(item: item, source: source)
                                }
                                .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
                                .padding(.top, 18)
                                loadMoreFooter
                            }
                        }
                        .mmAnimation(MMDesign.Motion.fade, value: isLoading)
                        .mmAnimation(MMDesign.Motion.fade, value: selectedCategoryId)
                    }
                }
                .padding(.bottom, MMDesign.Layout.pageBottomInset)
            }
            .refreshable {
                refreshFeedback = .refreshing
                await reload(force: true)
                refreshFeedback = lastReloadFailed ? .failed : .done
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                if refreshFeedback != .refreshing {
                    refreshFeedback = nil
                }
            }
            // Hero 沉浸到屏幕顶端：忽略顶部安全区，海报从状态栏
            // 之下延伸（状态栏叠加在海报上）；无 Hero 时保留安全区，
            // 问候头不被状态栏压住。
            .ignoresSafeArea(edges: showHero ? .top : [])
            .navigationBarHidden(true)
            // 根页显式恢复底栏：详情 push 时 hidden 覆盖本声明，
            // 返回（按钮/手势）落回根页即恢复，防底栏消失不回来。
            .mmShowTabBar()
            .mmPageBackground()
            .alert("出错了", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task(id: sourceIdentity) {
                if initialSeedSourceIdentity == sourceIdentity {
                    let wasFresh = initialSeedFresh
                    let wasStale = initialSeedStale
                    initialSeedSourceIdentity = nil
                    initialSeedFresh = false
                    initialSeedStale = false
                    if wasFresh {
                        // init() 已同步命中 fresh 缓存：零重复写 @State、零首页网络请求；
                        // 延后把未落盘的首两屏海报补写进 BingTVPosterThumbs，供下次秒出。
                        let urls = Array(homeItems.prefix(18).map(\.posterURL))
                            + Self.homeHistoryRecords(from: store)
                                .prefix(6).map(\.item.posterURL)
                        Task.detached(priority: .utility) {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            PosterImageLoader.shared.prefetch(urls: urls)
                        }
                        return
                    }
                    // stale 或 miss 都跳过二次同步盘查，直接走网络（stale 走 0.8s 延后静默刷新）。
                    await reload(force: false, seedState: wasStale ? .staleDisplayed : .knownMiss)
                } else {
                    restoreCache()
                    await reload()
                }
            }
            .onAppear {
                // 延后在后台预热已落盘豆瓣评分表，确保首次滚动快速命中内存快查表。
                Task.detached(priority: .utility) {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    await DoubanRatingService.shared.prewarmFromDisk()
                }
                // 仅无源时才需要剪贴板导入横幅，且延后到首帧之后再读系统剪贴板 IPC。
                guard store.currentSource == nil else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard store.currentSource == nil else { return }
                    detectClipboard()
                }
            }
            .sheet(isPresented: $showAIRecommend) {
                AIRecommendView().environmentObject(store)
            }
            .sheet(isPresented: $showImport) {
                SubscriptionImportView(initialURL: clipboardURL ?? "")
                    .environmentObject(store)
            }
            .sheet(isPresented: $showSourceSwitcher) {
                SourceSwitcherSheet()
                    .environmentObject(store)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .background {
                NavigationLink(isActive: Binding(
                    get: { continueDetailTarget != nil },
                    set: { if !$0 { continueDetailTarget = nil } })) {
                    if let target = continueDetailTarget {
                        DetailView(item: target.item, source: target.source)
                    }
                } label: { EmptyView() }.hidden()
            }
        }
        // 刷新浮层挂导航栈顶部（安全区下沿居中），不随 ScrollView
        // 内容走、不压 Hero 底部类型行；实心墨色胶囊保证压海报
        // 也读得清（深色白底黑字/浅色黑底白字，D4 黑白灰）。
        // Hero 贴顶不变，浮层只是 transient 覆盖且不拦点按。
        .overlay(alignment: .top) {
            if let refreshFeedback {
                HStack(spacing: 8) {
                    if refreshFeedback == .refreshing {
                        ProgressView()
                            .tint(MMDesign.onInk)
                            .scaleEffect(0.85)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: refreshFeedback == .done
                              ? "checkmark" : "exclamationmark.triangle")
                            .font(.footnote.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    Text(refreshFeedback.text)
                        .font(.footnote.weight(.semibold))
                }
                .foregroundColor(MMDesign.onInk)
                .padding(.horizontal, 16)
                .frame(minHeight: 40)
                .background(MMDesign.ink.opacity(0.92), in: Capsule())
                .overlay(Capsule()
                    .strokeBorder(MMDesign.onInk.opacity(0.14), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
                .padding(.top, 10)
                .allowsHitTesting(false)
                .transition(MMDesign.Motion.reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .offset(y: -8)))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(refreshFeedback.text)
            }
        }
        .mmAnimation(MMDesign.Motion.spring, value: refreshFeedback)
        .onChange(of: refreshFeedback) { feedback in
            if let feedback {
                UIAccessibility.post(notification: .announcement,
                                     argument: feedback.text)
            }
        }
    }

    // MARK: - D4 头部：对话问候 + 玻璃搜索

    private var greetingText: String {
        let hour = Calendar.current.component(.hour, from: Date())
        let weekday = ["周日","周一","周二","周三","周四","周五","周六"][
            Calendar.current.component(.weekday, from: Date()) - 1]
        let period = hour < 6 ? "夜里" : hour < 12 ? "上午" : hour < 18 ? "下午" : "晚上"
        return "\(weekday)\(period)"
    }

    private var greetingTitle: String {
        let hour = Calendar.current.component(.hour, from: Date())
        return hour < 6 ? "还没睡，看点什么？" : hour < 18 ? "今天想看点什么？" : "今晚想看点什么？"
    }

    private var greetingHeader: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(greetingText)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(MMDesign.textTertiary)
                Text(greetingTitle)
                    .font(.title.weight(.bold))
                    .tracking(-0.8)
                    .foregroundColor(MMDesign.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if store.currentSource != nil {
                    sourceSwitcherPill(dark: false)
                        .padding(.top, 10)
                }
            }
            Spacer()
            NavigationLink { SourceListView() } label: {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.headline.weight(.medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 44, height: 44)
                    .mmGlass(radius: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(MMPressStyle(scale: 0.92))
            .accessibilityLabel("源管理")
            .accessibilityHint("打开订阅和内容源管理")
        }
        .padding(.horizontal, MMDesign.Space.page)
        // 与其它根 Tab 的 52pt 页眉对齐标题基线；无 Hero 时不额外下沉。
        .padding(.top, 4)
        .frame(minHeight: 52, alignment: .top)
        .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.readableContentMaxWidth)
    }

    private var historyHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("历史观看")
                .font(.title3.weight(.bold))
                .tracking(-0.5)
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let openHistory {
                Button(action: openHistory) {
                    HStack(spacing: 3) {
                        Text("全部")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundColor(MMDesign.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MMPressStyle(scale: 0.96))
                .accessibilityLabel("查看全部历史观看")
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
    }

    // MARK: - AI 挑片入口（配置了 Key 才出现）

    private var aiEntry: some View {
        Button { showAIRecommend = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.headline.weight(.medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 44, height: 44)
                    .mmGlass(radius: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI 挑片")
                        .font(.callout.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                    Text("说说想看什么，我结合你的口味挑")
                        .font(.caption)
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(MMDesign.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(minHeight: 44)
            .mmGlass(radius: MMDesign.Radius.card)
            .contentShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .accessibilityLabel("AI 挑片")
        .accessibilityHint("说说想看什么，结合你的口味推荐")
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 14)
    }

    // MARK: - 接着看

    /// 主页历史：过滤源已删记录与短剧历史后再判空与截取，
    /// 全是短剧时整区隐藏、不留空标题栏（历史数据不删）。
    private var validHistory: [(record: HistoryRecord, source: SourceConfig)] {
        Self.homeHistoryEntries(from: store)
    }

    private func continueRow(entries: [(record: HistoryRecord, source: SourceConfig)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(entries.prefix(6)), id: \.record.id) { entry in
                    // 主页历史已过滤短剧条目（见 validHistory），
                    // 这里只剩影视条目，点按进详情续播。
                    Button {
                        continueDetailTarget = ContinueDetailTarget(
                            item: entry.record.item, source: entry.source)
                    } label: {
                        continueCard(entry.record)
                    }
                    .buttonStyle(MMPressStyle(scale: 0.98))
                    .accessibilityLabel(continueAccessibilityLabel(entry.record))
                    .accessibilityHint("打开详情并继续观看")
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }

    private func continueAccessibilityLabel(_ record: HistoryRecord) -> String {
        var parts = [record.item.title, record.sourceName,
                     record.episodeTitle]
        if record.durationSeconds > 0 {
            let percent = Int(min(max(record.positionSeconds / record.durationSeconds, 0), 1) * 100)
            parts.append("已看 \(percent)%")
            let remaining = max(record.durationSeconds - record.positionSeconds, 0)
            if remaining > 60 { parts.append("还剩 \(Int(remaining / 60)) 分钟") }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "，")
    }

    private func continueCard(_ record: HistoryRecord) -> some View {
        let progress = record.durationSeconds > 0
            ? min(max(record.positionSeconds / record.durationSeconds, 0), 1) : 0
        let remaining = max(record.durationSeconds - record.positionSeconds, 0)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                PosterView(urlString: record.item.posterURL, fillFrame: true)
                    .frame(width: horizontalSizeClass == .regular ? 140 : 118,
                           height: horizontalSizeClass == .regular ? 86 : 72)
                    .accessibilityHidden(true)
                    .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.thumb))
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.item.title)
                        .font(.headline.weight(.semibold))
                        .tracking(-0.25)
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(record.sourceName)
                            .font(.caption2.weight(.bold))
                            .foregroundColor(MMDesign.onInk)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(MMDesign.ink, in: Capsule())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(record.episodeTitle)
                            .font(.footnote)
                            .foregroundColor(MMDesign.textSecondary)
                            .lineLimit(2)
                        if progress > 0 {
                            Text("\(Int(progress * 100))%")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundColor(MMDesign.textSecondary)
                        }
                    }
                    if remaining > 60 {
                        Text("还剩 \(Int(remaining / 60)) 分钟")
                            .font(.footnote)
                            .foregroundColor(MMDesign.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(MMDesign.bgSubtle)
                    Capsule().fill(MMDesign.ink)
                        .frame(width: geo.size.width * progress)
                }
            }
            .frame(height: 4)
            .padding(.top, 14)
            .accessibilityHidden(true)
        }
        .padding(14)
        .frame(width: min(continueCardWidth, horizontalSizeClass == .regular ? 420 : 380))
        .mmCard()
    }

    // MARK: - 沉浸 Hero（抽离独立子视图 HeroCarouselView 隔离 4s 轮播状态）

    private var heroItems: [MediaItem] {
        var result: [MediaItem] = []
        result.reserveCapacity(6)
        for item in visibleHomeItems {
            if PosterView.normalizedURL(item.posterURL) != nil {
                result.append(item)
                if result.count == 6 { break }
            }
        }
        return result
    }

    /// 当前源名 + 上下箭头胶囊；源名过长截断，热区整胶囊可点。
    private func sourceSwitcherPill(dark: Bool) -> some View {
        Button { showSourceSwitcher = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Text(Self.shortSourceName(store.currentSource?.name))
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.bold))
                    .opacity(0.65)
                    .accessibilityHidden(true)
            }
            .foregroundColor(dark ? .white : MMDesign.textPrimary)
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .mmGlass(radius: 22, dark: dark)
            .contentShape(Capsule())
        }
        .buttonStyle(MMPressStyle(scale: 0.96))
        // overlay 会提议整屏宽，fixedSize 让胶囊贴合内容不被撑宽。
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("切换源，当前 \(store.currentSource?.name ?? "未选源")")
        .accessibilityHint("打开源列表选择当前内容源")
    }

    /// 源名截断（胶囊宽度可控，长名不溢出屏幕）。
    private static func shortSourceName(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "未选源" }
        return name.count > 12 ? String(name.prefix(12)) + "…" : name
    }

    /// 「为你挑的」标题行：切换源胶囊放这里（与下方分类/海报墙同属内容区，
    /// 不压 Hero 海报、不抢标题视觉，语义上正好控制下面这批内容来自哪个源）。
    private var feedHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                feedTitle
                Spacer(minLength: 0)
                sourceSwitcherPill(dark: false)
            }
            VStack(alignment: .leading, spacing: 10) {
                feedTitle
                sourceSwitcherPill(dark: false)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
    }

    private var feedTitle: some View {
        Text("为你挑的")
            .font(.title3.weight(.bold))
            .tracking(-0.5)
            .foregroundColor(MMDesign.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    /// 上拉加载更多哨兵：分类模式翻该分类；推荐模式用首个分类续页
    /// （home 接口本身无分页，旧实现推荐模式不挂哨兵，上拉毫无反应）。
    /// 源无分类时明确提示不支持分页，而不是静默无数据。
    @ViewBuilder
    private var loadMoreFooter: some View {
        if selectedCategoryId != nil {
            MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                             hasMore: categoryHasMore,
                             loadFailed: loadMoreFailed) {
                Task { await loadMoreCategory() }
            }
        } else if ShortDramaIsolationPolicy.homeCategories(
                    visibleCategories, source: store.currentSource).isEmpty {
            MMLoadMoreFooter(isLoadingMore: false, hasMore: false,
                             endText: "该源首页不支持分页") {}
        } else {
            MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                             hasMore: recommendHasMore,
                             loadFailed: loadMoreFailed) {
                Task { await loadMoreRecommend() }
            }
        }
    }

    // MARK: - 剪贴板一键导入

    private var clipboardBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.clipboard")
                .font(.callout.weight(.medium))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到剪贴板链接")
                    .font(.subheadline.weight(.semibold))
                Text(SensitiveDataRedactor.displayHost(for: clipboardURL))
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                Task { await importClipboard() }
            } label: {
                if isImportingClipboard {
                    ProgressView().frame(minWidth: 76, minHeight: 44)
                } else {
                    Text("一键导入")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(MMDesign.onInk)
                        .padding(.horizontal, 14)
                        .frame(minWidth: 76, minHeight: 44)
                        .background(MMDesign.ink, in: Capsule())
                        .contentShape(Capsule())
                }
            }
            .disabled(isImportingClipboard)
            .accessibilityLabel(isImportingClipboard ? "正在导入剪贴板链接" : "一键导入剪贴板链接")
        }
        .foregroundColor(MMDesign.textPrimary)
        .padding(16)
        .mmGlass(radius: MMDesign.Radius.card)
    }

    private func detectClipboard() {
        guard store.currentSource == nil,
              UIPasteboard.general.hasURLs || UIPasteboard.general.hasStrings,
              let text = UIPasteboard.general.string?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              OnboardingView.looksLikeSubscriptionURL(text),
              !store.subscriptions.contains(where: { $0.url == text })
        else { return }
        clipboardURL = text
    }

    private func importClipboard() async {
        guard let url = clipboardURL else { return }
        isImportingClipboard = true
        defer { isImportingClipboard = false }
        do {
            _ = try await SubscriptionImportHelper.importURL(url, store: store)
            clipboardURL = nil
        } catch {
            errorMessage = error.localizedDescription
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
                    categoryTask?.cancel()
                    loadGeneration += 1
                    resetLoadMore()
                    isLoading = false
                    loadFailure = nil
                    withMMAnimation(MMDesign.Motion.spring) {
                        selectedCategoryId = nil
                        categoryPage = 1
                        categoryHasMore = false
                        recommendPage = 0
                        recommendHasMore = true
                        loadMoreFailed = false
                        // 首页戳不是当前源时不拿旧 homeItems 冒充推荐。
                        if homeStampIsCurrent {
                            items = homeItems
                            itemsStamp = homeStamp
                        } else {
                            items = []
                            itemsStamp = nil
                        }
                    }
                }
                // 资源隔离：短剧分类整架不进首页分类栏，
                // 短剧分类只在短剧 Tab 召回。
                ForEach(ShortDramaIsolationPolicy.homeCategories(
                    visibleCategories, source: store.currentSource)) { category in
                    chip(title: category.name, isSelected: selectedCategoryId == category.id) {
                        categoryTask?.cancel()
                        categoryTask = Task { await loadCategory(category) }
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }

    private func chip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        MMChip(title: title, isSelected: isSelected, action: action)
    }

    // MARK: - 数据加载

    /// 切源/改配后先清屏再恢复本源缓存：旧实现 restoreCache 不清 items，
    /// 无缓存的新源会继续挂着旧源条目（点开串片）。缓存命中才上屏并打戳，
    /// 未命中保持清屏走骨架，绝不留旧内容冒充。
    private func restoreCache() {
        resetLoadMore()
        loadGeneration += 1
        categoryTask?.cancel()
        isLoading = false
        loadFailure = nil
        let cache = HomeDataCache.shared
        guard let source = store.currentSource else {
            clearContent()
            hasLoaded = true
            return
        }
        let homeStampValue = stamp(for: source, categoryId: nil)
        // init() 已同步命中同源缓存且当前就在推荐态时，零冗余状态写回，避免触发额外整页重绘。
        if homeStamp == homeStampValue, itemsStamp == homeStampValue,
           selectedCategoryId == nil, !homeItems.isEmpty {
            hasLoaded = true
            return
        }
        if cache.matches(source), !cache.items.isEmpty {
            let seedCategories = ShortDramaIsolationPolicy
                .homeCategories(cache.categories, source: source)
            let seedItems = ShortDramaIsolationPolicy
                .homeItems(cache.items, source: source)
            PosterImageLoader.shared.prehydrateVisibleFromDisk(
                urls: Self.firstScreenPosterURLs(homeItems: seedItems, history: Self.homeHistoryRecords(from: store)),
                maxPixel: 480,
                syncCount: 1
            )
            categories = seedCategories
            homeItems = seedItems
            homeStamp = homeStampValue
            selectedCategoryId = nil
            items = seedItems
            itemsStamp = homeStampValue
            hasLoaded = true
            return
        }
        if let snap = cache.lookupHome(source: source).value, !snap.items.isEmpty {
            let seedCategories = ShortDramaIsolationPolicy
                .homeCategories(snap.categories, source: source)
            let seedItems = ShortDramaIsolationPolicy
                .homeItems(snap.items, source: source)
            PosterImageLoader.shared.prehydrateVisibleFromDisk(
                urls: Self.firstScreenPosterURLs(homeItems: seedItems, history: Self.homeHistoryRecords(from: store)),
                maxPixel: 480,
                syncCount: 1
            )
            categories = seedCategories
            homeItems = seedItems
            homeStamp = homeStampValue
            selectedCategoryId = nil
            items = seedItems
            itemsStamp = homeStampValue
            cache.sourceId = source.id
            cache.fingerprint = source.configFingerprint
            cache.categories = seedCategories
            cache.items = seedItems
            hasLoaded = true
            return
        }
        clearContent()
        hasLoaded = false
    }

    /// 失败态重试：分类模式重拉该分类，推荐模式强制刷新首页。
    private func retryLoad() async {
        if let categoryId = selectedCategoryId,
           let category = visibleCategories.first(where: { $0.id == categoryId }) {
            await loadCategory(category)
        } else {
            await reload(force: true)
        }
    }

    private enum InitialSeedState {
        case none
        case staleDisplayed
        case knownMiss
    }

    private func reload(force: Bool = false, seedState: InitialSeedState = .none) async {
        resetLoadMore()
        categoryTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        guard let source = store.currentSource else {
            clearContent()
            isLoading = false
            hasLoaded = true
            return
        }
        // SWR 二级缓存（键带配置指纹）：fresh 秒出零网络；stale 先秒出再静默刷新。
        var hasDisplayedCache = (seedState == .staleDisplayed)
        if !force && seedState == .none {
            let lookup = await LocalCache.shared.lookupAsync(
                namespace: "home",
                key: "\(source.id.uuidString)#\(store.fingerprint(for: source))",
                as: HomeDataCache.HomeSnapshot.self
            )
            guard !Task.isCancelled, generation == loadGeneration, isStillCurrent(source) else { return }
            switch lookup {
            case .fresh(let snap) where !snap.items.isEmpty:
                applyHomeResult(source: source, categories: snap.categories, items: snap.items, persist: false)
                isLoading = false
                hasLoaded = true
                return
            case .stale(let snap) where !snap.items.isEmpty:
                applyHomeResult(source: source, categories: snap.categories, items: snap.items, persist: false)
                isLoading = false
                hasLoaded = true
                hasDisplayedCache = true
            default:
                break
            }
        }
        // 在屏内容不是本源本配置的（切源/改配后无缓存）：先清再载，
        // 旧内容不挂新源名下。stale 已上屏时戳已是本源，不误清。
        if !homeStampIsCurrent {
            clearContent()
        }
        if !hasDisplayedCache { isLoading = true }
        defer {
            if generation == loadGeneration {
                isLoading = false
                hasLoaded = true
            }
        }
        // 命中 stale 缓存已秒出首屏时，静默刷新延后 0.8s 再发起，
        // 避免冷启首秒就和首屏渲染/海报解码抢 CPU 与网络（尤其是 CSP 源需点火 JVM）。
        if hasDisplayedCache {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, generation == loadGeneration, isStillCurrent(source) else { return }
        }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            // 首页 25s 超时：无超时时源站挂起首页无限转圈。
            let result = try await AsyncTimeout.run(seconds: 25) {
                try await engine.home(config: source)
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: !result.items.isEmpty)
            // 代际+源+指纹三校验：切源/改配/新刷新后旧结果整批丢弃。
            guard generation == loadGeneration, isStillCurrent(source) else { return }
            lastReloadFailed = false
            // 空结果不覆盖已有海报（源站偶发空返回 != 真没内容）。
            if result.items.isEmpty, !visibleHomeItems.isEmpty {
                loadFailure = nil
                return
            }
            applyHomeResult(source: source, categories: result.categories, items: result.items, persist: true)
            let prefetchURLs = Array(homeItems.prefix(18).map(\.posterURL))
                + Self.homeHistoryRecords(from: store)
                    .prefix(6).map(\.item.posterURL)
            PosterImageLoader.shared.prefetch(urls: prefetchURLs)
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载完成: 分类 \(result.categories.count) / 条目 \(result.items.count) 隔离后分类 \(categories.count) / 条目 \(homeItems.count) \(Int(elapsedMs))ms")
        } catch {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: false)
            guard generation == loadGeneration, isStillCurrent(source) else { return }
            lastReloadFailed = true
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载失败: \(error.localizedDescription)")
            // 失败单独态（带重试），不与「暂无内容」混同；有缓存上屏时静默。
            if !hasDisplayedCache {
                loadFailure = error.localizedDescription
            }
        }
    }

    private func applyHomeResult(source: SourceConfig,
                                 categories newCategories: [MediaCategory],
                                 items newItems: [MediaItem],
                                 persist: Bool) {
        guard isStillCurrent(source) else { return }
        // 资源隔离摄入点：网络结果与 SWR 缓存都经此过滤，
        // 短剧分类整架与短剧形态条目不进首页（Hero/推荐同源）。
        let isolatedCategories = ShortDramaIsolationPolicy
            .homeCategories(newCategories, source: source)
        let isolatedItems = ShortDramaIsolationPolicy
            .homeItems(newItems, source: source)
        categories = isolatedCategories
        homeItems = isolatedItems
        homeStamp = stamp(for: source, categoryId: nil)
        selectedCategoryId = nil
        categoryPage = 1
        categoryHasMore = false
        recommendPage = 0
        recommendHasMore = true
        resetLoadMore()
        loadFailure = nil
        items = isolatedItems
        itemsStamp = homeStamp
        if persist {
            HomeDataCache.shared.storeHome(source: source, categories: isolatedCategories, items: isolatedItems)
        } else {
            HomeDataCache.shared.sourceId = source.id
            HomeDataCache.shared.fingerprint = source.configFingerprint
            HomeDataCache.shared.categories = isolatedCategories
            HomeDataCache.shared.items = isolatedItems
        }
    }

    private func loadCategory(_ category: MediaCategory) async {
        guard let source = store.currentSource else { return }
        // 资源隔离防线：短剧分类/专用短剧源不经首页加载
        // （分类栏已不展示，此处挡旧选中态/重试路径）。
        guard !ShortDramaClassifier.isShortCategory(category.name),
              !ShortDramaIsolationPolicy.isDedicatedShortDramaSource(source)
        else { return }
        loadGeneration += 1
        let generation = loadGeneration
        let categoryStamp = stamp(for: source, categoryId: category.id)
        resetLoadMore()
        withMMAnimation(MMDesign.Motion.spring) { selectedCategoryId = category.id }
        categoryPage = 1
        categoryHasMore = false
        loadMoreFailed = false
        loadFailure = nil

        var hasDisplayedCache = false
        switch await HomeDataCache.shared.lookupCategoryAsync(source: source, categoryId: category.id) {
        case .fresh(let cached) where !cached.isEmpty:
            guard !Task.isCancelled, generation == loadGeneration,
                  selectedCategoryId == category.id,
                  isStillCurrent(source) else { return }
            items = ShortDramaIsolationPolicy.homeItems(
                cached, source: source, categoryName: category.name)
            itemsStamp = categoryStamp
            categoryHasMore = true
            isLoading = false
            return
        case .stale(let cached) where !cached.isEmpty:
            guard !Task.isCancelled, generation == loadGeneration,
                  selectedCategoryId == category.id,
                  isStillCurrent(source) else { return }
            items = ShortDramaIsolationPolicy.homeItems(
                cached, source: source, categoryName: category.name)
            itemsStamp = categoryStamp
            categoryHasMore = true
            isLoading = false
            hasDisplayedCache = true
        default:
            // 切分类先清屏：无本分类缓存时不留上一分类内容冒充。
            items = []
            itemsStamp = nil
        }

        if !hasDisplayedCache { isLoading = true }
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let fetched = try await AsyncTimeout.run(seconds: 20) {
                try await engine.category(config: source, categoryId: category.id, page: 1)
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: !fetched.isEmpty)
            // 切分类/切源/改配后旧请求晚到不覆盖新上下文。
            guard !Task.isCancelled, generation == loadGeneration,
                  selectedCategoryId == category.id,
                  isStillCurrent(source) else { return }
            let isolated = ShortDramaIsolationPolicy.homeItems(
                fetched, source: source, categoryName: category.name)
            if !fetched.isEmpty {
                HomeDataCache.shared.storeCategory(source: source, categoryId: category.id, items: isolated)
                PosterImageLoader.shared.prefetch(urls: isolated.prefix(12).map(\.posterURL))
            }
            // 空分类显示空态，不能留上一分类内容冒充；仅当已上屏的是
            // 本分类 stale 缓存时保留（SWR 静默刷新不闪空）。
            if !fetched.isEmpty || !hasDisplayedCache {
                withMMAnimation(MMDesign.Motion.spring) {
                    items = isolated
                    itemsStamp = categoryStamp
                }
            }
            categoryHasMore = !fetched.isEmpty
            loadFailure = nil
        } catch {
            guard !Task.isCancelled, generation == loadGeneration,
                  selectedCategoryId == category.id,
                  isStillCurrent(source) else { return }
            AppLogger.shared.log("HOME", "分类 \(category.name) 加载失败: \(error.localizedDescription)")
            if !hasDisplayedCache {
                items = []
                itemsStamp = nil
                loadFailure = error.localizedDescription
            }
        }
    }

    /// 上拉加载分类下一页（捕获上下文戳+代际，串源/串分类结果丢弃）。
    private func loadMoreCategory() async {
        guard let categoryId = selectedCategoryId, categoryHasMore,
              let context = currentStamp, context.categoryId == categoryId,
              itemsStamp == context else { return }
        let generation = loadGeneration
        let result = await loadMore(categoryId: categoryId, page: categoryPage,
                                    hasMore: categoryHasMore,
                                    context: context, generation: generation)
        guard generation == loadGeneration, currentStamp == context else { return }
        categoryPage = result.page
        categoryHasMore = result.hasMore
    }

    /// 推荐模式上拉：home 无分页，用首个分类从第 1 页续（与首页条目去重）。
    private func loadMoreRecommend() async {
        guard selectedCategoryId == nil, recommendHasMore, homeStampIsCurrent,
              let first = ShortDramaIsolationPolicy.homeCategories(
                visibleCategories, source: store.currentSource).first,
              let context = currentStamp, itemsStamp == context else { return }
        let generation = loadGeneration
        let result = await loadMore(categoryId: first.id, page: recommendPage,
                                    hasMore: recommendHasMore,
                                    context: context, generation: generation)
        guard generation == loadGeneration, currentStamp == context else { return }
        recommendPage = result.page
        recommendHasMore = result.hasMore
    }

    /// 翻页核心：去重追加。整页都是已显示条目时不误判到底——推进页码继续
    /// 试下一页（最多连试 3 页），只有源站真返回空页才判定到底。
    /// 上下文校验：旧实现只校验分类，切源/改配/刷新后上拉结果仍追加到
    /// 新列表（串源）；现每页返回后校验代际+戳（源/指纹/分类）+在屏戳，
    /// 任一变化整页丢弃，且不误置 loadMoreFailed / 不误清新上拉状态。
    private func loadMore(categoryId: String, page startPage: Int,
                          hasMore startHasMore: Bool,
                          context: ContentStamp,
                          generation: Int) async -> (page: Int, hasMore: Bool) {
        var page = startPage
        var hasMore = startHasMore
        guard let source = store.currentSource,
              source.id == context.sourceId,
              source.configFingerprint == context.fingerprint,
              itemsStamp == context,
              hasMore, !isLoading, !isLoadingMore else { return (page, hasMore) }
        loadMoreToken += 1
        let token = loadMoreToken
        isLoadingMore = true
        loadMoreFailed = false
        defer { if token == loadMoreToken { isLoadingMore = false } }
        func stillCurrent() -> Bool {
            generation == loadGeneration
                && currentStamp == context
                && itemsStamp == context
                && isStillCurrent(source)
        }
        let engine = EngineRegistry.shared.engine(for: source)
        for _ in 0..<3 {
            let nextPage = page + 1
            do {
                // 上拉 20s 超时：源站挂起时 isLoadingMore 不再无限
                // 占用，超时走失败态（页脚可点重试）。
                let fetched = try await AsyncTimeout.run(seconds: 20) {
                    try await engine.category(config: source,
                                              categoryId: categoryId,
                                              page: nextPage)
                }
                guard stillCurrent() else { return (page, hasMore) }
                if fetched.isEmpty {
                    hasMore = false
                    AppLogger.shared.log("HOME", "分类 \(categoryId) 第 \(nextPage) 页为空，已到底")
                    return (page, hasMore)
                }
                page = nextPage
                let existing = Set(items.map { $0.id })
                // 上拉续页同样隔离：短剧形态条目不追加进首页，
                // 整页被隔离时按整页重复继续试下一页（下方逻辑）。
                let categoryName = categories
                    .first(where: { $0.id == categoryId })?.name
                let fresh = ShortDramaIsolationPolicy.homeItems(
                    fetched, source: source, categoryName: categoryName)
                    .filter { !existing.contains($0.id) }
                AppLogger.shared.log("HOME", "分类 \(categoryId) 第 \(nextPage) 页: 返回 \(fetched.count) 条, 新增 \(fresh.count) 条")
                if !fresh.isEmpty {
                    items.append(contentsOf: fresh)
                    return (page, hasMore)
                }
                // 整页重复：继续试下一页，不判定到底。
            } catch {
                guard stillCurrent() else { return (page, hasMore) }
                loadMoreFailed = true
                AppLogger.shared.log("HOME", "分类加载更多失败: \(error.localizedDescription)")
                return (page, hasMore)
            }
        }
        // 连试 3 页全重复：源站忽略 page 参数，判定到底防页脚无限续触发打源站。
        return (page, false)
    }
}

// MARK: - 独立 Hero 轮播子视图（4s 自动切页与状态变化隔离，零触发整页 HomeView.body 重算）

private struct HeroCarouselView: View {
    let items: [MediaItem]
    let source: SourceConfig?

    private final class PauseDeadlineBox {
        var until: Date? = nil
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .largeTitle) private var heroHeight: CGFloat = 540
    @ScaledMetric(relativeTo: .largeTitle) private var heroTitleSize: CGFloat = 38
    @State private var heroIndex = 0
    @State private var heroPauseBox = PauseDeadlineBox()
    @State private var heroVisible = false
    @State private var heroAutoAdvancing = false

    private func heroAccessibilityLabel(_ item: MediaItem) -> String {
        let meta = HeroTextPolicy.dedupedParts(
            [item.year, item.area, item.typeName])
        var parts = [item.title] + meta
        if let remarks = item.remarks, !remarks.isEmpty { parts.append(remarks) }
        if let description = item.description, !description.isEmpty {
            let deduped = HeroTextPolicy.dedupedTagDescription(
                description, excluding: meta)
            if !deduped.isEmpty { parts.append(deduped) }
        }
        return parts.joined(separator: "，")
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $heroIndex) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    NavigationLink {
                        if let source {
                            DetailView(item: item, source: source)
                        }
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            PosterView(urlString: item.posterURL, fillFrame: true, cornerRadius: 0)
                                .frame(maxWidth: .infinity)
                                .frame(height: min(heroHeight, 680))
                                .clipped()
                            LinearGradient(stops: [
                                .init(color: .black.opacity(0.35), location: 0),
                                .init(color: .clear, location: 0.32),
                                .init(color: .black.opacity(0.55), location: 0.62),
                                .init(color: .black.opacity(0.88), location: 0.9),
                                .init(color: MMDesign.bgCanvas, location: 1),
                            ], startPoint: .top, endPoint: .bottom)
                                .frame(height: min(heroHeight, 680))
                            VStack(alignment: .leading, spacing: 0) {
                                HeroRatingBadge(item: item)
                                Text(item.title)
                                    .font(.system(size: min(heroTitleSize, 54), weight: .bold)).tracking(-0.7)
                                    .foregroundColor(.white).lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .shadow(color: .black.opacity(0.75), radius: 10, y: 2)
                                    .padding(.top, 10)
                                let meta = HeroTextPolicy.dedupedParts(
                                    [item.year, item.area, item.typeName])
                                if !meta.isEmpty {
                                    Text(meta.joined(separator: " · "))
                                        .font(.footnote.weight(.medium))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .foregroundColor(.white.opacity(0.92))
                                        .shadow(color: .black.opacity(0.7), radius: 6, y: 1)
                                        .padding(.top, 7)
                                }
                                // 标签串去重并剔除 meta 已有词（防「电视剧」
                                // 两行重复）；散文描述原样，空则整行隐藏。
                                let heroDescription = item.description.map {
                                    HeroTextPolicy.dedupedTagDescription(
                                        $0, excluding: meta)
                                } ?? ""
                                if !heroDescription.isEmpty {
                                    Text(heroDescription)
                                        .font(.footnote).lineSpacing(4)
                                        .foregroundColor(.white.opacity(0.88))
                                        .shadow(color: .black.opacity(0.7), radius: 6, y: 1)
                                        .lineLimit(3).padding(.top, 8)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, MMDesign.Space.page)
                            .padding(.bottom, 44)
                            .frame(maxWidth: horizontalSizeClass == .regular ? 760 : .infinity,
                                   alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("精选推荐，第 \(index + 1) 项，共 \(items.count) 项，\(heroAccessibilityLabel(item))")
                    .accessibilityHint("打开详情")
                    .tag(index)
                    .ignoresSafeArea(edges: .top)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea(edges: .top)
            .frame(height: min(heroHeight, 680))
            HStack(spacing: 6) {
                ForEach(items.indices, id: \.self) { index in
                    Capsule()
                        .fill(index == heroIndex ? Color.white : Color.white.opacity(0.35))
                        .frame(width: index == heroIndex ? 18 : 6, height: 6)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.28), in: Capsule())
            .padding(.bottom, 14)
            .accessibilityHidden(true)
            .mmAnimation(MMDesign.Motion.spring, value: heroIndex)
        }
        // Hero 是固定高度沉浸区：文字上限 AX2，避免 AX5 时标题/简介
        // 占满海报并与页码、后续分区互相遮挡；VoiceOver 标签不受影响。
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .onChange(of: heroIndex) { _ in
            if !heroAutoAdvancing {
                heroPauseBox.until = Date().addingTimeInterval(8)
            }
            heroAutoAdvancing = false
        }
        .onChange(of: items.count) { count in
            if heroIndex >= count { heroIndex = max(count - 1, 0) }
        }
        .onAppear { heroVisible = true }
        .onDisappear { heroVisible = false }
        .task(id: items.count) {
            guard items.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled, heroVisible,
                      !MMDesign.Motion.reduceMotion,
                      items.count > 1 else { continue }
                if let pauseUntil = heroPauseBox.until, Date() < pauseUntil {
                    continue
                }
                heroAutoAdvancing = true
                withMMAnimation(MMDesign.Motion.spring) {
                    heroIndex = (heroIndex + 1) % items.count
                }
            }
        }
    }
}

// MARK: - Hero 评分徽章（豆瓣优先，备注评分/备注文案兜底）

private struct HeroRatingBadge: View {
    let item: MediaItem
    private let cacheKey: String
    private let parsedRemarksScore: Double?
    @State private var douban: Double? = nil

    init(item: MediaItem) {
        self.item = item
        self.cacheKey = DoubanRatingService.cacheKey(title: item.title, year: item.year)
        self.parsedRemarksScore = Self.remarksScore(item.remarks)
    }

    var body: some View {
        let displayedDouban = douban ?? DoubanRatingService.cachedRatingSync(forKey: cacheKey)
        // ZStack 恒在层级中，保证无备注时 .task 也触发查豆瓣分。
        ZStack(alignment: .leading) {
            if let score = displayedDouban {
                HStack(spacing: 5) {
                    Text("豆瓣").font(.caption.weight(.bold))
                    Text(String(format: "%.1f", score))
                        .font(.footnote.weight(.heavy)).monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: 25)
                .background(Color(red: 0.0, green: 0.62, blue: 0.28).opacity(0.92),
                            in: Capsule())
            } else if let score = parsedRemarksScore {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill").font(.caption2)
                    Text(String(format: "%.1f", score))
                        .font(.caption.weight(.bold)).monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9).padding(.vertical, 4).frame(minHeight: 24)
                .background(.white.opacity(0.18), in: Capsule())
            } else if let remarks = item.remarks, !remarks.isEmpty {
                Text(remarks)
                    .font(.caption.weight(.bold)).foregroundColor(.white)
                    .padding(.horizontal, 9).padding(.vertical, 4).frame(minHeight: 24)
                    .background(.white.opacity(0.18), in: Capsule())
            }
        }
        .accessibilityHidden(true)
        .mmAnimation(MMDesign.Motion.fade, value: displayedDouban)
        .task(id: cacheKey) {
            if let hit = DoubanRatingService.cachedRatingSync(forKey: cacheKey) {
                douban = hit
                return
            }
            // 冷启首帧延后 300ms 再发起豆瓣查询，避免在首帧 50ms 内与海报加载抢网络和正则编译。
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            douban = await DoubanRatingService.shared.rating(title: item.title, year: item.year)
        }
    }

    private static let remarksScoreRegex = try? NSRegularExpression(
        pattern: #"(?:评分|score)?\s*([0-9](?:\.[0-9])?)\s*分"#,
        options: .caseInsensitive
    )

    /// 从 remarks（如「8.7分」「评分8.7」）解析评分；无评分返回 nil。
    private static func remarksScore(_ remarks: String?) -> Double? {
        guard let remarks, let regex = remarksScoreRegex,
              let match = regex.firstMatch(in: remarks, range: NSRange(remarks.startIndex..., in: remarks)),
              let range = Range(match.range(at: 1), in: remarks),
              let value = Double(remarks[range]), value > 0, value <= 10
        else { return nil }
        return value
    }
}

// MARK: - 切换源抽屉（首页快捷键）

/// 快速切换当前源：搜索 + 启用源列表，点选即切换并关闭。
/// 源可能上百个，故用可搜索列表而非 Menu 长菜单。
struct SourceSwitcherSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var candidates: [SourceConfig] {
        let ready = store.sources.filter { $0.enabled && $0.isEngineReady }
        let enabled = store.sources.filter { $0.enabled }
        let base = !ready.isEmpty ? ready : (!enabled.isEmpty ? enabled : store.sources)
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(candidates) { source in
                        sourceRow(source)
                    }
                    if candidates.isEmpty {
                        EmptyStateView(title: "没有匹配的源",
                                       message: "换个关键词，或到源管理里添加。",
                                       systemImage: "antenna.radiowaves.left.and.right")
                            .frame(minHeight: 220)
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.top, 14)
                .padding(.bottom, MMDesign.Layout.sheetBottomInset)
                .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            }
            .mmPageBackground()
            .navigationTitle("切换源")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索源名")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func sourceRow(_ source: SourceConfig) -> some View {
        let isCurrent = store.currentSource?.id == source.id
        let selectable = source.enabled && source.isEngineReady
        return Button {
            guard selectable else { return }
            withMMAnimation(MMDesign.Motion.spring) { store.setCurrentSource(id: source.id) }
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.medium))
                    .foregroundColor(isCurrent ? MMDesign.textPrimary : MMDesign.textTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.name)
                        .font(.subheadline.weight(isCurrent ? .semibold : .medium))
                        .foregroundColor(selectable ? MMDesign.textPrimary : MMDesign.textTertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(source.kind.displayName
                         + (!source.enabled ? " · 已停用" : (source.isEngineReady ? "" : " · 引擎待接入")))
                        .font(.caption)
                        .foregroundColor(MMDesign.textSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if isCurrent {
                    Text("当前")
                        .font(.caption.weight(.bold))
                        .foregroundColor(MMDesign.onInk)
                        .padding(.horizontal, 8).padding(.vertical, 3).frame(minHeight: 21)
                        .background(MMDesign.ink, in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .opacity(selectable ? 1 : 0.55)
            .mmCard(radius: 18)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .accessibilityLabel("\(source.name)\(isCurrent ? "，当前源" : "")\(selectable ? "" : "，不可用")")
        .accessibilityHint(selectable ? "切换为当前内容源" : "该源已停用或引擎待接入")
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }
}
