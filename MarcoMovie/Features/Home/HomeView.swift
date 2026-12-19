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
    var categories: [MediaCategory] = []
    var items: [MediaItem] = []

    func lookupHome(sourceId: UUID) -> CacheLookup<HomeSnapshot> {
        LocalCache.shared.lookup(namespace: "home", key: sourceId.uuidString, as: HomeSnapshot.self)
    }

    func storeHome(sourceId: UUID, categories: [MediaCategory], items: [MediaItem]) {
        self.sourceId = sourceId
        self.categories = categories
        self.items = items
        LocalCache.shared.store(
            HomeSnapshot(categories: categories, items: items),
            namespace: "home",
            key: sourceId.uuidString,
            ttl: 300,
            staleTTL: 86400 * 7
        )
    }

    func lookupCategory(sourceId: UUID, categoryId: String) -> CacheLookup<[MediaItem]> {
        LocalCache.shared.lookup(namespace: "category", key: "\(sourceId.uuidString)#\(categoryId)", as: [MediaItem].self)
    }

    func storeCategory(sourceId: UUID, categoryId: String, items: [MediaItem]) {
        LocalCache.shared.store(
            items,
            namespace: "category",
            key: "\(sourceId.uuidString)#\(categoryId)",
            ttl: 180,
            staleTTL: 86400
        )
    }
}

/// 首页：当前源分类横滑 + 海报网格 + 下拉刷新；无源时引导添加。
struct HomeView: View {
    @EnvironmentObject private var store: AppStore

    @State private var categories: [MediaCategory] = []
    @State private var homeItems: [MediaItem] = []
    @State private var items: [MediaItem] = []
    @State private var selectedCategoryId: String? = nil // nil = 推荐
    @State private var isLoading = false
    @State private var hasLoaded = false
    @State private var errorMessage: String? = nil
    @State private var clipboardURL: String? = nil
    @State private var showImport = false
    @State private var isImportingClipboard = false
    @State private var showAIRecommend = false
    @State private var showSourceSwitcher = false
    @State private var heroIndex = 0
    @State private var categoryPage = 1
    @State private var categoryHasMore = false
    @State private var isLoadingMore = false
    /// 推荐模式翻页：home 接口无分页，用首个分类续页喂「为你挑的」海报墙。
    @State private var recommendPage = 0
    @State private var categoryTask: Task<Void, Never>? = nil
    @State private var recommendHasMore = true
    @State private var loadMoreFailed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if store.currentSource != nil, !homeItems.isEmpty {
                        heroCarousel
                    } else {
                        greetingHeader
                    }
                    if AIService.isEnabled {
                        aiEntry
                    }
                    if !store.history.isEmpty {
                        SectionHeader(title: "历史观看", subtitle: "全部")
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        continueRow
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
                        if (isLoading || !hasLoaded) && items.isEmpty {
                            MMSkeletonGrid().padding(.top, 18)
                                .transition(.mmStateSwap)
                        } else if items.isEmpty {
                            EmptyStateView(title: "暂无内容",
                                           message: "当前源没有返回条目，下拉刷新重试。",
                                           systemImage: "film")
                                .frame(minHeight: 300)
                                .transition(.mmStateSwap)
                        } else if let source = store.currentSource {
                            MediaGrid(items: items) { item in
                                DetailView(item: item, source: source)
                            }
                            .padding(.top, 18)
                            .transition(.mmStateSwap)
                            loadMoreFooter
                        }
                    }
                }
                .mmAnimation(MMDesign.Motion.fade, value: isLoading)
                .mmAnimation(MMDesign.Motion.spring, value: items.isEmpty)
                .mmAnimation(MMDesign.Motion.spring, value: selectedCategoryId)
                .mmAnimation(MMDesign.Motion.spring, value: store.currentSourceId)
                .mmAnimation(MMDesign.Motion.spring, value: clipboardURL)
                .padding(.bottom, 110)
            }
            .refreshable { await reload(force: true) }
            .navigationBarHidden(true)
            .mmPageBackground()
            .alert("出错了", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task(id: store.currentSourceId) {
                restoreCache()
                await reload()
            }
            .onAppear {
                // 延迟到首帧之后再查剪贴板，避免冷启动主线程同步 UIPasteboard IPC。
                guard store.currentSource == nil else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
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

    private var continueRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(store.history.prefix(6))) { record in
                    if let source = store.sources.first(where: { $0.id == record.sourceId }) {
                        NavigationLink {
                            DetailView(item: record.item, source: source)
                        } label: {
                            continueCard(record)
                        }
                        .buttonStyle(MMPressStyle(scale: 0.98))
                    }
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

    // MARK: - 沉浸 Hero（全屏海报轮播）

    private var heroItems: [MediaItem] {
        Array(homeItems.filter { $0.posterURL != nil }.prefix(6))
    }

    private var heroCarousel: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $heroIndex) {
                ForEach(Array(heroItems.enumerated()), id: \.element.id) { index, item in
                    NavigationLink {
                        if let source = store.currentSource {
                            DetailView(item: item, source: source)
                        }
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            PosterView(urlString: item.posterURL, fillFrame: true, cornerRadius: 0)
                                .frame(maxWidth: .infinity)
                                .frame(height: 540)
                                .clipped()
                            LinearGradient(colors: [.black.opacity(0.25), .clear,
                                                    .black.opacity(0.55), MMDesign.bgCanvas],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: 540)
                            VStack(alignment: .leading, spacing: 0) {
                                HeroRatingBadge(item: item)
                                Text(item.title)
                                    .font(.system(size: 38, weight: .bold)).tracking(-0.7)
                                    .foregroundColor(.white).lineLimit(2)
                                    .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
                                    .padding(.top, 10)
                                let meta = [item.year, item.area, item.typeName]
                                    .compactMap { $0 }.filter { !$0.isEmpty }
                                if !meta.isEmpty {
                                    Text(meta.joined(separator: " · "))
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(.white.opacity(0.8))
                                        .padding(.top, 7)
                                }
                                if let description = item.description, !description.isEmpty {
                                    Text(description)
                                        .font(.system(size: 13.5)).lineSpacing(4)
                                        .foregroundColor(.white.opacity(0.75))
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
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 540)
            HStack(spacing: 6) {
                ForEach(heroItems.indices, id: \.self) { index in
                    Capsule()
                        .fill(index == heroIndex ? Color.white : Color.white.opacity(0.35))
                        .frame(width: index == heroIndex ? 18 : 6, height: 6)
                }
            }
            .padding(.bottom, 18)
            .mmAnimation(MMDesign.Motion.spring, value: heroIndex)
        }
        .padding(.top, -8)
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
        } else if categories.isEmpty {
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
                            PosterView(urlString: homeItems.indices.contains(index)
                                       ? homeItems[index].posterURL : nil, fillFrame: true)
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
                    withMMAnimation(MMDesign.Motion.spring) {
                        selectedCategoryId = nil
                        categoryPage = 1
                        categoryHasMore = false
                        recommendPage = 0
                        recommendHasMore = true
                        loadMoreFailed = false
                        items = homeItems
                    }
                }
                ForEach(categories) { category in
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

    private func restoreCache() {
        let cache = HomeDataCache.shared
        guard let source = store.currentSource else { return }
        if cache.sourceId == source.id, !cache.items.isEmpty {
            categories = cache.categories
            homeItems = cache.items
            if selectedCategoryId == nil { items = cache.items }
            hasLoaded = true
            return
        }
        if let snap = cache.lookupHome(sourceId: source.id).value, !snap.items.isEmpty {
            categories = snap.categories
            homeItems = snap.items
            if selectedCategoryId == nil { items = snap.items }
            cache.sourceId = source.id
            cache.categories = snap.categories
            cache.items = snap.items
            hasLoaded = true
        }
    }

    private func reload(force: Bool = false) async {
        categoryTask?.cancel()
        guard let source = store.currentSource else {
            categories = []
            homeItems = []
            items = []
            hasLoaded = true
            return
        }
        // SWR 二级缓存：fresh 直接秒出零网络；stale 先秒出再静默后台刷新。
        var hasDisplayedCache = false
        if !force {
            switch HomeDataCache.shared.lookupHome(sourceId: source.id) {
            case .fresh(let snap) where !snap.items.isEmpty:
                applyHomeResult(source: source, categories: snap.categories, items: snap.items, persist: false)
                hasLoaded = true
                return
            case .stale(let snap) where !snap.items.isEmpty:
                applyHomeResult(source: source, categories: snap.categories, items: snap.items, persist: false)
                hasLoaded = true
                hasDisplayedCache = true
            default:
                break
            }
        }
        if !hasDisplayedCache { isLoading = true }
        defer { isLoading = false; hasLoaded = true }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.home(config: source)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: !result.items.isEmpty)
            guard store.currentSource?.id == source.id else { return }
            if result.items.isEmpty, !homeItems.isEmpty,
               HomeDataCache.shared.sourceId == source.id {
                return
            }
            applyHomeResult(source: source, categories: result.categories, items: result.items, persist: true)
            PosterImageLoader.shared.prefetch(urls: result.items.prefix(12).map(\.posterURL))
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载完成: 分类 \(result.categories.count) / 条目 \(result.items.count) \(Int(elapsedMs))ms")
        } catch {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: false)
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载失败: \(error.localizedDescription)")
            if !hasDisplayedCache {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyHomeResult(source: SourceConfig,
                                 categories newCategories: [MediaCategory],
                                 items newItems: [MediaItem],
                                 persist: Bool) {
        categories = newCategories
        homeItems = newItems
        selectedCategoryId = nil
        categoryPage = 1
        categoryHasMore = false
        recommendPage = 0
        recommendHasMore = true
        loadMoreFailed = false
        items = newItems
        if persist {
            HomeDataCache.shared.storeHome(sourceId: source.id, categories: newCategories, items: newItems)
        } else {
            HomeDataCache.shared.sourceId = source.id
            HomeDataCache.shared.categories = newCategories
            HomeDataCache.shared.items = newItems
        }
    }

    private func loadCategory(_ category: MediaCategory) async {
        guard let source = store.currentSource else { return }
        withMMAnimation(MMDesign.Motion.spring) { selectedCategoryId = category.id }
        categoryPage = 1
        categoryHasMore = false

        var hasDisplayedCache = false
        switch HomeDataCache.shared.lookupCategory(sourceId: source.id, categoryId: category.id) {
        case .fresh(let cached) where !cached.isEmpty:
            items = cached
            categoryHasMore = true
            isLoading = false
            return
        case .stale(let cached) where !cached.isEmpty:
            items = cached
            categoryHasMore = true
            hasDisplayedCache = true
        default:
            break
        }

        if !hasDisplayedCache { isLoading = true }
        defer {
            if selectedCategoryId == category.id { isLoading = false }
        }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let fetched = try await engine.category(config: source, categoryId: category.id, page: 1)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            SourceHealthTracker.shared.record(sourceId: source.id, elapsedMs: elapsedMs, succeeded: !fetched.isEmpty)
            guard !Task.isCancelled, selectedCategoryId == category.id else { return }
            if !fetched.isEmpty {
                HomeDataCache.shared.storeCategory(sourceId: source.id, categoryId: category.id, items: fetched)
                PosterImageLoader.shared.prefetch(urls: fetched.prefix(12).map(\.posterURL))
            }
            if !fetched.isEmpty || items.isEmpty { withMMAnimation(MMDesign.Motion.spring) { items = fetched } }
            categoryHasMore = !fetched.isEmpty
        } catch {
            guard !Task.isCancelled, selectedCategoryId == category.id else { return }
            AppLogger.shared.log("HOME", "分类 \(category.name) 加载失败: \(error.localizedDescription)")
            if !hasDisplayedCache {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 上拉加载分类下一页。
    private func loadMoreCategory() async {
        guard let categoryId = selectedCategoryId, categoryHasMore else { return }
        let result = await loadMore(categoryId: categoryId, page: categoryPage,
                                    hasMore: categoryHasMore) { selectedCategoryId == categoryId }
        categoryPage = result.page
        categoryHasMore = result.hasMore
    }

    /// 推荐模式上拉：home 无分页，用首个分类从第 1 页续（与首页条目去重）。
    private func loadMoreRecommend() async {
        guard selectedCategoryId == nil, recommendHasMore,
              let first = categories.first else { return }
        let result = await loadMore(categoryId: first.id, page: recommendPage,
                                    hasMore: recommendHasMore) { selectedCategoryId == nil }
        recommendPage = result.page
        recommendHasMore = result.hasMore
    }

    /// 翻页核心：去重追加。整页都是已显示条目时不误判到底——推进页码继续
    /// 试下一页（最多连试 3 页），只有源站真返回空页才判定到底。
    /// 旧实现 fresh 为空即 hasMore=false，推荐续页/源站重复页会一页就死。
    private func loadMore(categoryId: String, page startPage: Int,
                          hasMore startHasMore: Bool,
                          stillCurrent: () -> Bool) async -> (page: Int, hasMore: Bool) {
        var page = startPage
        var hasMore = startHasMore
        guard let source = store.currentSource,
              hasMore, !isLoading, !isLoadingMore else { return (page, hasMore) }
        isLoadingMore = true
        loadMoreFailed = false
        defer { isLoadingMore = false }
        let engine = EngineRegistry.shared.engine(for: source)
        for _ in 0..<3 {
            let nextPage = page + 1
            do {
                let fetched = try await engine.category(config: source,
                                                        categoryId: categoryId, page: nextPage)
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
        return (page, hasMore)
    }
}

// MARK: - Hero 评分徽章（豆瓣优先，备注评分/备注文案兜底）

private struct HeroRatingBadge: View {
    let item: MediaItem
    @State private var douban: Double? = nil

    var body: some View {
        // ZStack 恒在层级中，保证无备注时 .task 也触发查豆瓣分。
        ZStack(alignment: .leading) {
            if let douban {
                HStack(spacing: 5) {
                    Text("豆瓣").font(.system(size: 11.5, weight: .bold))
                    Text(String(format: "%.1f", douban))
                        .font(.system(size: 13, weight: .heavy)).monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10).frame(height: 25)
                .background(Color(red: 0.0, green: 0.62, blue: 0.28).opacity(0.92),
                            in: Capsule())
            } else if let score = Self.remarksScore(item.remarks) {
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
        .mmAnimation(MMDesign.Motion.fade, value: douban)
        .task(id: "\(item.title)|\(item.year ?? "")") {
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
        let enabled = store.sources.filter { $0.enabled }
        let base = enabled.isEmpty ? store.sources : enabled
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
        return Button {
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
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(1)
                    Text(source.kind.displayName + (source.isEngineReady ? "" : " · 引擎待接入"))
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
            .mmCard(radius: 18)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .accessibilityLabel("\(source.name)\(isCurrent ? "，当前源" : "")")
    }
}
