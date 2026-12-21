import SwiftUI
import UIKit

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
                PosterImageLoader.shared.prehydrateVisibleFromDisk(
                    urls: Self.firstScreenPosterURLs(homeItems: cache.items, history: appStore.history),
                    maxPixel: 480,
                    syncCount: 2
                )
                _categories = State(initialValue: cache.categories)
                _homeItems = State(initialValue: cache.items)
                _items = State(initialValue: cache.items)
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
                cache.sourceId = source.id
                cache.fingerprint = fp
                cache.categories = snap.categories
                cache.items = snap.items
                PosterImageLoader.shared.prehydrateVisibleFromDisk(
                    urls: Self.firstScreenPosterURLs(homeItems: snap.items, history: appStore.history),
                    maxPixel: 480,
                    syncCount: 2
                )
                _categories = State(initialValue: snap.categories)
                _homeItems = State(initialValue: snap.items)
                _items = State(initialValue: snap.items)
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
                    }
                    if !historyEntries.isEmpty {
                        SectionHeader(title: "历史观看",
                                      subtitle: openHistory != nil ? "全部" : nil,
                                      action: openHistory)
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        continueRow(entries: historyEntries)
                    }
                    if store.currentSource == nil {
                        // 无源空状态对齐安卓：文案 + 导入入口 + 推荐榜单
                        VStack(alignment: .leading, spacing: 0) {
                            Text("尚未导入片源配置，可先导入订阅源或查看推荐榜单")
                                .font(.system(size: 14))
                                .foregroundColor(MMDesign.textSecondary)
                                .padding(.horizontal, MMDesign.Space.page)
                                .padding(.top, 28)
                            if clipboardURL != nil {
                                clipboardBanner
                                    .transition(.mmFloatUp)
                                    .padding(.horizontal, MMDesign.Space.page)
                                    .padding(.top, 16)
                            }
                            Button { showImport = true } label: {
                                Text("导入订阅源")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(MMDesign.onInk)
                                    .frame(height: 46)
                                    .padding(.horizontal, 28)
                                    .background(MMDesign.ink)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(MMPressStyle(scale: 0.98))
                            .padding(.horizontal, MMDesign.Space.page)
                            .padding(.top, 16)
                        }
                        .mmAnimation(MMDesign.Motion.spring, value: clipboardURL)
                        HomeRecommendationsView { showImport = true }
                    } else {
                        // 媒体库区仅接入网盘/Emby/Jellyfin/AList 时显示；
                        // 纯导入接口（订阅源）不显示，避免与分类重复。
                        if !store.cloudAccounts.isEmpty {
                            SectionHeader(title: "媒体库", subtitle: "")
                                .padding(.top, 30).padding(.bottom, 14)
                            mediaLibraryCards
                        }
                        feedHeader
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        categoryBar
                        Group {
                            if (isLoading || !hasLoaded) && activeItems.isEmpty {
                                MMSkeletonGrid().padding(.top, 18)
                            } else if activeItems.isEmpty, let loadFailure {
                                EmptyStateView(title: "加载失败",
                                               message: loadFailure,
                                               systemImage: "wifi.exclamationmark",
                                               actionTitle: "重试") {
                                    Task { await retryLoad() }
                                }
                                .frame(minHeight: 300)
                            } else if activeItems.isEmpty {
                                EmptyStateView(title: "暂无内容",
                                               message: "当前源没有返回条目，下拉刷新重试。",
                                               systemImage: "film")
                                    .frame(minHeight: 300)
                            } else if let source = itemsSource {
                                MediaGrid(items: activeItems) { item in
                                    DetailView(item: item, source: source)
                                }
                                .padding(.top, 18)
                                loadMoreFooter
                            }
                        }
                        .mmAnimation(MMDesign.Motion.fade, value: isLoading)
                        .mmAnimation(MMDesign.Motion.fade, value: selectedCategoryId)
                    }
                }
                .padding(.bottom, 110)
            }
            .refreshable { await reload(force: true) }
            // Hero 沉浸到屏幕顶端：忽略顶部安全区，海报从状态栏
            // 之下延伸（状态栏叠加在海报上）；无 Hero 时保留安全区，
            // 问候头不被状态栏压住。
            .ignoresSafeArea(edges: showHero ? .top : [])
            .navigationBarHidden(true)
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
                            + store.history.prefix(6).map(\.item.posterURL)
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
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text(greetingText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(MMDesign.textTertiary)
                Text(greetingTitle)
                    .font(MMDesign.Typography.greeting)
                    .tracking(-0.8)
                    .foregroundColor(MMDesign.textPrimary)
                if store.currentSource != nil {
                    sourceSwitcherPill(dark: false)
                        .padding(.top, 10)
                }
            }
            Spacer()
            NavigationLink { SourceListView() } label: {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 42, height: 42)
                    .mmGlass(radius: 21)
            }
            .buttonStyle(MMPressStyle(scale: 0.92))
            .accessibilityLabel("源管理")
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 26)
    }

    // MARK: - AI 挑片入口（配置了 Key 才出现）

    private var aiEntry: some View {
        Button { showAIRecommend = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 42, height: 42)
                    .mmGlass(radius: 21)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI 挑片")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(MMDesign.textPrimary)
                    Text("说说想看什么，我结合你的口味挑")
                        .font(.system(size: 12.5))
                        .foregroundColor(MMDesign.textTertiary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(MMDesign.textTertiary)
            }
            .padding(14)
            .mmGlass(radius: MMDesign.Radius.card)
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 14)
    }

    // MARK: - 接着看

    /// 过滤掉源已被删除的历史记录后再判空与截取，避免残留空标题栏。
    private var validHistory: [(record: HistoryRecord, source: SourceConfig)] {
        store.history.compactMap { record in
            guard let source = store.source(byId: record.sourceId) else { return nil }
            return (record, source)
        }
    }

    private func continueRow(entries: [(record: HistoryRecord, source: SourceConfig)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(entries.prefix(6)), id: \.record.id) { entry in
                    NavigationLink {
                        DetailView(item: entry.record.item, source: entry.source)
                    } label: {
                        continueCard(entry.record)
                    }
                    .buttonStyle(MMPressStyle(scale: 0.98))
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }

    private func continueCard(_ record: HistoryRecord) -> some View {
        let progress = record.durationSeconds > 0
            ? min(max(record.positionSeconds / record.durationSeconds, 0), 1) : 0
        let remaining = max(record.durationSeconds - record.positionSeconds, 0)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                PosterView(urlString: record.item.posterURL, fillFrame: true)
                    .frame(width: 118, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.thumb))
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.item.title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .tracking(-0.25)
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(record.sourceName)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(MMDesign.onInk)
                            .padding(.horizontal, 7).frame(height: 20)
                            .background(MMDesign.ink, in: Capsule())
                            .lineLimit(1)
                        Text(record.episodeTitle)
                            .font(.system(size: 13))
                            .foregroundColor(MMDesign.textTertiary)
                            .lineLimit(1)
                        if progress > 0 {
                            Text("\(Int(progress * 100))%")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundColor(MMDesign.textSecondary)
                        }
                    }
                    if remaining > 60 {
                        Text("还剩 \(Int(remaining / 60)) 分钟")
                            .font(.system(size: 13))
                            .foregroundColor(MMDesign.textTertiary)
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
        }
        .padding(14)
        .frame(width: 312)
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
                    .font(.system(size: 12, weight: .semibold))
                Text(Self.shortSourceName(store.currentSource?.name))
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .opacity(0.65)
            }
            .foregroundColor(dark ? .white : MMDesign.textPrimary)
            .padding(.horizontal, 13)
            .frame(height: 36)
            .mmGlass(radius: 18, dark: dark)
            .contentShape(Capsule())
        }
        .buttonStyle(MMPressStyle(scale: 0.96))
        // overlay 会提议整屏宽，fixedSize 让胶囊贴合内容不被撑宽。
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("切换源，当前 \(store.currentSource?.name ?? "未选源")")
    }

    /// 源名截断（胶囊宽度可控，长名不溢出屏幕）。
    private static func shortSourceName(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "未选源" }
        return name.count > 12 ? String(name.prefix(12)) + "…" : name
    }

    /// 「为你挑的」标题行：切换源胶囊放这里（与下方分类/海报墙同属内容区，
    /// 不压 Hero 海报、不抢标题视觉，语义上正好控制下面这批内容来自哪个源）。
    private var feedHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("为你挑的")
                .font(MMDesign.Typography.sectionTitle)
                .tracking(-0.5)
                .foregroundColor(MMDesign.textPrimary)
            Spacer(minLength: 0)
            sourceSwitcherPill(dark: false)
        }
        .padding(.horizontal, MMDesign.Space.page)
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
        } else if visibleCategories.isEmpty {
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

    /// 媒体库大卡横滑：已接入的网盘/媒体库账号（纯订阅源不显示此区）。
    private var mediaLibraryCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(store.cloudAccounts.enumerated()), id: \.element.id) { index, account in
                    NavigationLink { CloudHomeView() } label: {
                        ZStack(alignment: .bottomLeading) {
                            PosterView(urlString: visibleHomeItems.indices.contains(index)
                                       ? visibleHomeItems[index].posterURL : nil, fillFrame: true)
                                .frame(width: 168, height: 104)
                                .clipped()
                            LinearGradient(colors: [.clear, .black.opacity(0.72)],
                                           startPoint: .center, endPoint: .bottom)
                                .frame(width: 168, height: 104)
                            VStack(alignment: .leading, spacing: 2) {
                                Image(systemName: account.kind.systemImage)
                                    .font(.system(size: 15, weight: .semibold))
                                Text(account.name.isEmpty ? account.kind.displayName : account.name)
                                    .font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                Text(account.kind.displayName)
                                    .font(.system(size: 11.5)).foregroundColor(.white.opacity(0.75))
                            }
                            .foregroundColor(.white)
                            .padding(14)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18)
                            .stroke(Color.white.opacity(0.12), lineWidth: 0.6))
                    }
                    .buttonStyle(MMPressStyle(scale: 0.98))
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }


    // MARK: - 剪贴板一键导入

    private var clipboardBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 16, weight: .medium))
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到剪贴板链接")
                    .font(.system(size: 14, weight: .semibold))
                Text(clipboardURL ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(MMDesign.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Task { await importClipboard() }
            } label: {
                if isImportingClipboard {
                    ProgressView().frame(width: 64, height: 34)
                } else {
                    Text("一键导入")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(MMDesign.onInk)
                        .frame(width: 76, height: 34)
                        .background(MMDesign.ink)
                        .clipShape(Capsule())
                }
            }
            .disabled(isImportingClipboard)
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
                ForEach(visibleCategories) { category in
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
            PosterImageLoader.shared.prehydrateVisibleFromDisk(
                urls: Self.firstScreenPosterURLs(homeItems: cache.items, history: store.history),
                maxPixel: 480,
                syncCount: 1
            )
            categories = cache.categories
            homeItems = cache.items
            homeStamp = homeStampValue
            selectedCategoryId = nil
            items = cache.items
            itemsStamp = homeStampValue
            hasLoaded = true
            return
        }
        if let snap = cache.lookupHome(source: source).value, !snap.items.isEmpty {
            PosterImageLoader.shared.prehydrateVisibleFromDisk(
                urls: Self.firstScreenPosterURLs(homeItems: snap.items, history: store.history),
                maxPixel: 480,
                syncCount: 1
            )
            categories = snap.categories
            homeItems = snap.items
            homeStamp = homeStampValue
            selectedCategoryId = nil
            items = snap.items
            itemsStamp = homeStampValue
            cache.sourceId = source.id
            cache.fingerprint = source.configFingerprint
            cache.categories = snap.categories
            cache.items = snap.items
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
            // 空结果不覆盖已有海报（源站偶发空返回 != 真没内容）。
            if result.items.isEmpty, !visibleHomeItems.isEmpty {
                loadFailure = nil
                return
            }
            applyHomeResult(source: source, categories: result.categories, items: result.items, persist: true)
            let prefetchURLs = Array(result.items.prefix(18).map(\.posterURL))
                + store.history.prefix(6).map(\.item.posterURL)
            PosterImageLoader.shared.prefetch(urls: prefetchURLs)
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载完成: 分类 \(result.categories.count) / 条目 \(result.items.count) \(Int(elapsedMs))ms")
        } catch {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: false)
            guard generation == loadGeneration, isStillCurrent(source) else { return }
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
        categories = newCategories
        homeItems = newItems
        homeStamp = stamp(for: source, categoryId: nil)
        selectedCategoryId = nil
        categoryPage = 1
        categoryHasMore = false
        recommendPage = 0
        recommendHasMore = true
        resetLoadMore()
        loadFailure = nil
        items = newItems
        itemsStamp = homeStamp
        if persist {
            HomeDataCache.shared.storeHome(source: source, categories: newCategories, items: newItems)
        } else {
            HomeDataCache.shared.sourceId = source.id
            HomeDataCache.shared.fingerprint = source.configFingerprint
            HomeDataCache.shared.categories = newCategories
            HomeDataCache.shared.items = newItems
        }
    }

    private func loadCategory(_ category: MediaCategory) async {
        guard let source = store.currentSource else { return }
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
            items = cached
            itemsStamp = categoryStamp
            categoryHasMore = true
            isLoading = false
            return
        case .stale(let cached) where !cached.isEmpty:
            guard !Task.isCancelled, generation == loadGeneration,
                  selectedCategoryId == category.id,
                  isStillCurrent(source) else { return }
            items = cached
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
            if !fetched.isEmpty {
                HomeDataCache.shared.storeCategory(source: source, categoryId: category.id, items: fetched)
                PosterImageLoader.shared.prefetch(urls: fetched.prefix(12).map(\.posterURL))
            }
            // 空分类显示空态，不能留上一分类内容冒充；仅当已上屏的是
            // 本分类 stale 缓存时保留（SWR 静默刷新不闪空）。
            if !fetched.isEmpty || !hasDisplayedCache {
                withMMAnimation(MMDesign.Motion.spring) {
                    items = fetched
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
              let first = visibleCategories.first,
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
                let fresh = fetched.filter { !existing.contains($0.id) }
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

    @State private var heroIndex = 0
    @State private var heroPauseBox = PauseDeadlineBox()
    @State private var heroVisible = false
    @State private var heroAutoAdvancing = false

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
                                .frame(height: 540)
                                .clipped()
                            LinearGradient(stops: [
                                .init(color: .black.opacity(0.35), location: 0),
                                .init(color: .clear, location: 0.32),
                                .init(color: .black.opacity(0.55), location: 0.62),
                                .init(color: .black.opacity(0.88), location: 0.9),
                                .init(color: MMDesign.bgCanvas, location: 1),
                            ], startPoint: .top, endPoint: .bottom)
                                .frame(height: 540)
                            VStack(alignment: .leading, spacing: 0) {
                                HeroRatingBadge(item: item)
                                Text(item.title)
                                    .font(.system(size: 38, weight: .bold)).tracking(-0.7)
                                    .foregroundColor(.white).lineLimit(2)
                                    .shadow(color: .black.opacity(0.75), radius: 10, y: 2)
                                    .padding(.top, 10)
                                let meta = [item.year, item.area, item.typeName]
                                    .compactMap { $0 }.filter { !$0.isEmpty }
                                if !meta.isEmpty {
                                    Text(meta.joined(separator: " · "))
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(.white.opacity(0.92))
                                        .shadow(color: .black.opacity(0.7), radius: 6, y: 1)
                                        .padding(.top, 7)
                                }
                                if let description = item.description, !description.isEmpty {
                                    Text(description)
                                        .font(.system(size: 13.5)).lineSpacing(4)
                                        .foregroundColor(.white.opacity(0.88))
                                        .shadow(color: .black.opacity(0.7), radius: 6, y: 1)
                                        .lineLimit(2).padding(.top, 8)
                                }
                            }
                            .padding(.horizontal, MMDesign.Space.page)
                            .padding(.bottom, 44)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                    .tag(index)
                    .ignoresSafeArea(edges: .top)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea(edges: .top)
            .frame(height: 540)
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
            .mmAnimation(MMDesign.Motion.spring, value: heroIndex)
        }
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
                    Text("豆瓣").font(.system(size: 11.5, weight: .bold))
                    Text(String(format: "%.1f", score))
                        .font(.system(size: 13, weight: .heavy)).monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10).frame(height: 25)
                .background(Color(red: 0.0, green: 0.62, blue: 0.28).opacity(0.92),
                            in: Capsule())
            } else if let score = parsedRemarksScore {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill").font(.system(size: 11))
                    Text(String(format: "%.1f", score))
                        .font(.system(size: 12.5, weight: .bold)).monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9).frame(height: 24)
                .background(.white.opacity(0.18), in: Capsule())
            } else if let remarks = item.remarks, !remarks.isEmpty {
                Text(remarks)
                    .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                    .padding(.horizontal, 9).frame(height: 24)
                    .background(.white.opacity(0.18), in: Capsule())
            }
        }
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
                .padding(.vertical, 14)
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
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(isCurrent ? MMDesign.textPrimary : MMDesign.textTertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.name)
                        .font(.system(size: 15.5, weight: isCurrent ? .semibold : .medium))
                        .foregroundColor(selectable ? MMDesign.textPrimary : MMDesign.textTertiary)
                        .lineLimit(1)
                    Text(source.kind.displayName
                         + (!source.enabled ? " · 已停用" : (source.isEngineReady ? "" : " · 引擎待接入")))
                        .font(.system(size: 12))
                        .foregroundColor(MMDesign.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isCurrent {
                    Text("当前")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(MMDesign.onInk)
                        .padding(.horizontal, 8).frame(height: 21)
                        .background(MMDesign.ink, in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
            .opacity(selectable ? 1 : 0.55)
            .mmCard(radius: 18)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .accessibilityLabel("\(source.name)\(isCurrent ? "，当前源" : "")")
    }
}
