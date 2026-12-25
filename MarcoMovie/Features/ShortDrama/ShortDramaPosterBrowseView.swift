import SwiftUI

// MARK: - 短剧海报选片（剧场页，线 A 新增入口）
//
// 用户纠正口径：「不是去掉海报选片的入口，是要增加海报选片的
// 入口」「参考红果短剧的做法」「显示集数和选集也参考红果」。
// 本页即红果式「剧场」在缤果TV 的对应物，只借鉴信息架构与
// 交互，不复制素材/文案/代码，视觉仍 D4 黑白灰玻璃：
//
//   红果做法                  → 本页对应
//   剧场频道（分类横滑）       → 全部/热门/追剧中 + 供给 typeName 频道
//   热播榜单分区               → 热门推荐横滑榜（供给序，插件源优先）
//   海报网格选片               → 三列海报网格（iPad 五列/大字体两列）
//   海报角标总集数/更新至N集   → episodeBadgeText 如实标注
//   看到第X集/追剧            → 历史集名解析已看进度 + 卡片追剧心形
//   点海报进剧集播放           → onSelect 回调进 Feed 剧集模式
//   长按/详情看简介选集        → ShortDramaInfoSheet（简介/选集/追剧）
//
// 差异取舍（供给现实决定，不假装）：
// - 无播放量/热度字段，榜单序 = 供给序（专用插件源优先+跨源
//   去重多样化），不编造播放数字；
// - 频道只用供给真实 typeName，没有就只剩全部/热门/追剧中，
//   不预置题材频道冒充供给；
// - 集数只报 remarks/totalEpisodes 实数，未知不显示角标。

/// 海报选片纯逻辑（频道/筛选/榜单，单测覆盖）。
enum ShortDramaPosterBrowseLogic {

    /// 频道哨兵值（与真实 typeName 区分，typeName 不会等于此串）。
    static let channelAll = "__all__"
    static let channelHot = "__hot__"
    static let channelFavorites = "__favorites__"

    /// 供给真实频道：typeName 去重保序。本身就是「短剧/竖屏剧」
    /// 这类形态词的 typeName 不是题材频道，剔除；上限 12 防横滑失控。
    static func channels(items: [ShortDramaFeedItem]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for feedItem in items {
            guard let raw = feedItem.item.typeName else { continue }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !seen.contains(name),
                  ShortDramaClassifier.keywordLevel(name) == nil else { continue }
            seen.insert(name)
            result.append(name)
            if result.count >= 12 { break }
        }
        return result
    }

    /// 来源筛选项：去重保序（插件源在供给序里靠前，自然排前）。
    static func sources(items: [ShortDramaFeedItem]) -> [SourceConfig] {
        var seen = Set<UUID>()
        var result: [SourceConfig] = []
        for feedItem in items where !seen.contains(feedItem.source.id) {
            seen.insert(feedItem.source.id)
            result.append(feedItem.source)
        }
        return result
    }

    /// 热门榜：供给序前 N（供给已做插件优先+多样化）。
    /// 无热度字段，不二次排序假装热度。
    static func hotItems(items: [ShortDramaFeedItem],
                         limit: Int = 9) -> [ShortDramaFeedItem] {
        Array(items.prefix(max(limit, 0)))
    }

    /// 频道 + 来源 + 搜索 + 追剧四维筛选，保供给序。
    /// favoriteIDs 为已追剧的 feedItem.id 集合（视图层从
    /// AppStore 收藏映射，纯逻辑不读全局状态）。
    static func filter(items: [ShortDramaFeedItem],
                       channel: String,
                       sourceId: UUID?,
                       query: String,
                       favoriteIDs: Set<String>) -> [ShortDramaFeedItem] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { feedItem in
            switch channel {
            case channelAll, channelHot:
                break
            case channelFavorites:
                guard favoriteIDs.contains(feedItem.id) else { return false }
            default:
                guard feedItem.item.typeName?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == channel
                else { return false }
            }
            if let sourceId, feedItem.source.id != sourceId { return false }
            if !keyword.isEmpty {
                let haystack = [feedItem.item.title,
                                feedItem.item.typeName ?? "",
                                feedItem.source.name]
                    .joined(separator: " ")
                guard haystack.localizedCaseInsensitiveContains(keyword)
                else { return false }
            }
            return true
        }
    }

    /// 加载更多合并：按 id 去重保序，慢源后到只追加不打乱已读。
    static func merge(existing: [ShortDramaFeedItem],
                      incoming: [ShortDramaFeedItem]) -> [ShortDramaFeedItem] {
        var seen = Set(existing.map(\.id))
        var result = existing
        for feedItem in incoming where !seen.contains(feedItem.id) {
            seen.insert(feedItem.id)
            result.append(feedItem)
        }
        return result
    }
}

/// 短剧剧场海报选片页。
///
/// 接线（主线/线 B）：Feed 顶栏加「剧场」入口呈现本页
/// （sheet/fullScreenCover/push 均可）；点海报走 onSelect，
/// 主线据此关选片页并让 Feed 跳到该剧（剧集模式续播），
/// onSelectEpisode 为信息页选集直达（未传则选集也走 onSelect
/// 回 Feed 抽屉）。items 传 Feed 已召回条目可零额外召回；
/// 传 nil 时本页自经 ShortDramaLiveProvider 召回首批+加载更多。
struct ShortDramaPosterBrowseView: View {
    private let injectedItems: [ShortDramaFeedItem]?
    private let onSelect: (ShortDramaFeedItem) -> Void
    private let onSelectEpisode: ((ShortDramaFeedItem, Int) -> Void)?
    private let onClose: (() -> Void)?
    private let onImportSource: (() -> Void)?

    @ObservedObject private var store = AppStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var loadedItems: [ShortDramaFeedItem] = []
    @State private var nextCursor: String? = nil
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var loadError: String? = nil
    @State private var hasLoaded = false
    @State private var channel: String = ShortDramaPosterBrowseLogic.channelAll
    @State private var sourceFilter: UUID? = nil
    @State private var query: String = ""
    @State private var infoTarget: ShortDramaFeedItem? = nil
    /// 自召回供给实例常驻本页：cursor 分页的源序缓存不随
    /// loadMore 重建漂移（注入 items 时不使用）。
    @State private var provider = ShortDramaLiveProvider()

    init(items: [ShortDramaFeedItem]? = nil,
         onSelect: @escaping (ShortDramaFeedItem) -> Void,
         onSelectEpisode: ((ShortDramaFeedItem, Int) -> Void)? = nil,
         onClose: (() -> Void)? = nil,
         onImportSource: (() -> Void)? = nil) {
        self.injectedItems = items
        self.onSelect = onSelect
        self.onSelectEpisode = onSelectEpisode
        self.onClose = onClose
        self.onImportSource = onImportSource
    }

    private var items: [ShortDramaFeedItem] { injectedItems ?? loadedItems }

    private var favoriteIDs: Set<String> {
        Set(items.filter {
            store.isFavorite(item: $0.item, sourceId: $0.source.id)
        }.map(\.id))
    }

    private var visibleItems: [ShortDramaFeedItem] {
        ShortDramaPosterBrowseLogic.filter(
            items: items, channel: channel, sourceId: sourceFilter,
            query: query, favoriteIDs: favoriteIDs)
    }

    private var showsHotSection: Bool {
        channel == ShortDramaPosterBrowseLogic.channelAll
            && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sourceFilter == nil
            && items.count >= 6
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                searchField
                channelBar
                sourceBar
                content
            }
            .padding(.bottom, MMDesign.Layout.pageBottomInset)
            .mmReadableContentWidth()
        }
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .navigationBarHidden(true)
        .mmHideTabBar()
        .task {
            if injectedItems == nil && !hasLoaded {
                await loadFirst()
            }
        }
        .refreshable {
            if injectedItems == nil {
                await loadFirst()
            }
        }
        .sheet(item: $infoTarget) { feedItem in
            infoSheet(feedItem)
        }
    }

    // MARK: 头部 / 搜索 / 频道 / 来源

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("剧场")
                    .font(MMDesign.Typography.largeTitle)
                    .tracking(-0.6)
                    .foregroundColor(MMDesign.textPrimary)
                    .mmAccessibilityHeader()
                Text(items.isEmpty ? "短剧海报选片" : "短剧选片 · 共\(items.count)部")
                    .font(MMDesign.Typography.caption)
                    .foregroundColor(MMDesign.textSecondary)
            }
            Spacer(minLength: 0)
            if let onClose {
                MMGlassCircleButton(systemImage: "xmark",
                                    accessibilityLabel: "关闭剧场",
                                    action: onClose)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 12)
        .padding(.bottom, 14)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(MMDesign.Typography.scaled(size: 14, weight: .medium,
                                                 relativeTo: .footnote))
                .foregroundColor(MMDesign.textTertiary)
                .mmDecorative()
            TextField("搜短剧", text: $query)
                .font(MMDesign.Typography.body)
                .foregroundColor(MMDesign.textPrimary)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityLabel("搜索短剧")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(MMDesign.Typography.scaled(size: 15, relativeTo: .body))
                        .foregroundColor(MMDesign.textTertiary)
                        .mmMinimumTouchTarget()
                        .contentShape(Rectangle())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .mmGlass(radius: 24)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 14)
    }

    private var channelBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                MMChip(title: "全部",
                       isSelected: channel == ShortDramaPosterBrowseLogic.channelAll) {
                    channel = ShortDramaPosterBrowseLogic.channelAll
                }
                MMChip(title: "热门",
                       isSelected: channel == ShortDramaPosterBrowseLogic.channelHot) {
                    channel = ShortDramaPosterBrowseLogic.channelHot
                }
                MMChip(title: "追剧中",
                       isSelected: channel == ShortDramaPosterBrowseLogic.channelFavorites) {
                    channel = ShortDramaPosterBrowseLogic.channelFavorites
                }
                ForEach(ShortDramaPosterBrowseLogic.channels(items: items),
                        id: \.self) { name in
                    MMChip(title: name, isSelected: channel == name) {
                        channel = name
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var sourceBar: some View {
        let sources = ShortDramaPosterBrowseLogic.sources(items: items)
        if sources.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    MMChip(title: "全部来源", isSelected: sourceFilter == nil) {
                        sourceFilter = nil
                    }
                    ForEach(sources) { source in
                        MMChip(title: source.name,
                               isSelected: sourceFilter == source.id) {
                            sourceFilter = source.id
                        }
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            }
            .padding(.bottom, 6)
        }
    }

    // MARK: 内容分区

    @ViewBuilder
    private var content: some View {
        if isLoading && items.isEmpty {
            MMSkeletonGrid(voiceOverLabel: "正在加载短剧")
                .padding(.top, 18)
        } else if let loadError, items.isEmpty {
            EmptyStateView(title: "加载失败",
                           message: loadError,
                           systemImage: "wifi.exclamationmark",
                           actionTitle: "重试") {
                Task { await loadFirst() }
            }
            .frame(minHeight: 320)
        } else if items.isEmpty {
            EmptyStateView(title: "还没有短剧可挑",
                           message: "导入带短剧的源之后，这里就能看海报选片。",
                           systemImage: "rectangle.stack.badge.play",
                           actionTitle: onImportSource == nil ? nil : "去导入源",
                           action: onImportSource)
                .frame(minHeight: 320)
        } else if visibleItems.isEmpty {
            EmptyStateView(
                title: channel == ShortDramaPosterBrowseLogic.channelFavorites
                    ? "还没有追的剧" : "没有符合的短剧",
                message: channel == ShortDramaPosterBrowseLogic.channelFavorites
                    ? "在海报上点心形追剧，追的剧会出现在这里。"
                    : "换个频道、来源或关键词试试。",
                systemImage: channel == ShortDramaPosterBrowseLogic.channelFavorites
                    ? "heart" : "film")
                .frame(minHeight: 320)
        } else {
            if showsHotSection {
                hotSection
                sectionTitle("全部短剧")
            }
            if channel == ShortDramaPosterBrowseLogic.channelHot {
                hotList
            } else {
                posterGrid
            }
            if injectedItems == nil && nextCursor != nil {
                MMLoadMoreFooter(isLoadingMore: isLoadingMore,
                                 hasMore: true) {
                    Task { await loadMore() }
                }
                .padding(.top, 24)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(MMDesign.Typography.sectionTitle)
            .tracking(-0.4)
            .foregroundColor(MMDesign.textPrimary)
            .mmAccessibilityHeader()
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, 26)
            .padding(.bottom, 14)
    }

    /// 热门推荐榜（横滑）：名次 + 海报 + 集数角标，点按进剧集播放。
    private var hotSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("热门推荐")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(Array(ShortDramaPosterBrowseLogic
                        .hotItems(items: items).enumerated()),
                            id: \.element.id) { index, feedItem in
                        hotCard(rank: index + 1, feedItem: feedItem)
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            }
        }
    }

    private func hotCard(rank: Int, feedItem: ShortDramaFeedItem) -> some View {
        Button { onSelect(feedItem) } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    PosterView(urlString: feedItem.item.posterURL, maxPixel: 420)
                        .overlay(alignment: .topLeading) {
                            ShortDramaBadge().padding(6)
                        }
                        .overlay(alignment: .bottomLeading) {
                            episodeBadge(feedItem)
                        }
                    Text("\(rank)")
                        .font(MMDesign.Typography.scaled(size: 30, weight: .heavy,
                                                         relativeTo: .largeTitle))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.55), radius: 4, x: 0, y: 1)
                        .padding(.leading, 8)
                        .padding(.bottom, 22)
                        .mmDecorative()
                }
                Text(feedItem.item.title)
                    .font(Theme.cardTitleFont)
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(width: 112, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle(scale: 0.97))
        .accessibilityLabel(cardAccessibilityLabel(feedItem, rank: rank))
        .accessibilityHint("点按进入播放")
        .accessibilityAction(named: "查看简介") { infoTarget = feedItem }
        .contextMenu {
            Button { infoTarget = feedItem } label: {
                Label("查看简介", systemImage: "info.circle")
            }
            Button { toggleFavorite(feedItem) } label: {
                Label(isFavorite(feedItem) ? "取消追剧" : "追剧",
                      systemImage: isFavorite(feedItem) ? "heart.slash" : "heart")
            }
        }
    }

    /// 热门频道：榜单行（名次/海报/集数/已看/追剧），红果榜单式。
    private var hotList: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(visibleItems.enumerated()),
                    id: \.element.id) { index, feedItem in
                hotRow(rank: index + 1, feedItem: feedItem)
                if index < visibleItems.count - 1 {
                    Divider()
                        .overlay(MMDesign.hairline)
                        .padding(.leading, 96)
                }
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 8)
    }

    private func hotRow(rank: Int, feedItem: ShortDramaFeedItem) -> some View {
        HStack(spacing: 12) {
            Text("\(rank)")
                .font(MMDesign.Typography.scaled(size: 20, weight: .heavy,
                                                 relativeTo: .title3))
                .foregroundColor(rank <= 3 ? MMDesign.textPrimary
                                 : MMDesign.textTertiary)
                .frame(width: 28)
                .mmDecorative()
            Button { onSelect(feedItem) } label: {
                HStack(spacing: 12) {
                    PosterView(urlString: feedItem.item.posterURL, maxPixel: 240)
                        .frame(width: 52)
                        .overlay(alignment: .topLeading) {
                            ShortDramaBadge().padding(4)
                        }
                        .mmDecorative()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(feedItem.item.title)
                            .font(MMDesign.Typography.scaled(size: 15, weight: .semibold,
                                                             relativeTo: .subheadline))
                            .foregroundColor(MMDesign.textPrimary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                        Text(metaLine(feedItem))
                            .font(MMDesign.Typography.caption)
                            .foregroundColor(MMDesign.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MMPressStyle(scale: 0.98))
            .accessibilityLabel(cardAccessibilityLabel(feedItem, rank: rank))
            .accessibilityHint("点按进入播放")
            .accessibilityAction(named: "查看简介") { infoTarget = feedItem }
            favoriteButton(feedItem)
        }
        .padding(.vertical, 10)
        .contextMenu {
            Button { infoTarget = feedItem } label: {
                Label("查看简介", systemImage: "info.circle")
            }
        }
    }

    private var posterGrid: some View {
        let columns = MMDesign.Layout.mediaGridColumnCount(
            isRegularWidth: horizontalSizeClass == .regular,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(),
                                               spacing: MMDesign.Space.grid,
                                               alignment: .top),
                           count: columns),
            spacing: 20) {
            ForEach(visibleItems) { feedItem in
                posterCard(feedItem)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, showsHotSection ? 0 : 14)
    }

    private func posterCard(_ feedItem: ShortDramaFeedItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Button { onSelect(feedItem) } label: {
                    PosterView(urlString: feedItem.item.posterURL, maxPixel: 420)
                        .overlay(alignment: .topLeading) {
                            ShortDramaBadge().padding(6)
                        }
                        .overlay(alignment: .bottom) {
                            episodeBadgeBar(feedItem)
                        }
                        .contentShape(RoundedRectangle(
                            cornerRadius: MMDesign.Radius.poster, style: .continuous))
                }
                .buttonStyle(MMPressStyle(scale: 0.97))
                .accessibilityLabel(cardAccessibilityLabel(feedItem, rank: nil))
                .accessibilityHint("点按进入播放")
                .accessibilityAction(named: "查看简介") { infoTarget = feedItem }
                .accessibilityAction(named: isFavorite(feedItem) ? "取消追剧" : "追剧") {
                    toggleFavorite(feedItem)
                }
                favoriteButton(feedItem)
                    .padding(4)
            }
            Button { onSelect(feedItem) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(feedItem.item.title)
                        .font(Theme.cardTitleFont)
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    Text(metaLine(feedItem))
                        .font(Theme.cardSubtitleFont)
                        .foregroundColor(MMDesign.textTertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    if let progress = watchedProgress(feedItem) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(MMDesign.bgSubtle)
                                Capsule().fill(MMDesign.ink)
                                    .frame(width: geo.size.width * progress)
                            }
                        }
                        .frame(height: 3)
                        .padding(.top, 2)
                        .mmDecorative()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(MMPressStyle(scale: 0.98))
            .accessibilityHidden(true)
        }
        .contextMenu {
            Button { infoTarget = feedItem } label: {
                Label("查看简介", systemImage: "info.circle")
            }
            Button { toggleFavorite(feedItem) } label: {
                Label(isFavorite(feedItem) ? "取消追剧" : "追剧",
                      systemImage: isFavorite(feedItem) ? "heart.slash" : "heart")
            }
        }
    }

    // MARK: 卡片零件

    @ViewBuilder
    private func episodeBadge(_ feedItem: ShortDramaFeedItem) -> some View {
        if let text = ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: feedItem.totalEpisodes,
            remarks: feedItem.item.remarks) {
            Text(text)
                .font(MMDesign.Typography.badge)
                .foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.62), in: Capsule())
                .padding(6)
                .mmDecorative()
        }
    }

    /// 网格卡集数条：海报底部渐变压「全80集/更新至12集」，
    /// 与影视卡 remarks 条同口径，但文案经集数策略如实生成。
    @ViewBuilder
    private func episodeBadgeBar(_ feedItem: ShortDramaFeedItem) -> some View {
        if let text = ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: feedItem.totalEpisodes,
            remarks: feedItem.item.remarks) {
            HStack {
                Text(text)
                    .font(MMDesign.Typography.badge)
                    .foregroundColor(.white)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .background(LinearGradient(
                colors: [.clear, .black.opacity(0.72)],
                startPoint: .top, endPoint: .bottom))
            .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.poster))
            .mmDecorative()
        }
    }

    private func favoriteButton(_ feedItem: ShortDramaFeedItem) -> some View {
        let favorite = isFavorite(feedItem)
        return Button { toggleFavorite(feedItem) } label: {
            Image(systemName: favorite ? "heart.fill" : "heart")
                .font(MMDesign.Typography.scaled(size: 14, weight: .semibold,
                                                 relativeTo: .footnote))
                .foregroundColor(favorite ? MMDesign.onInk : .white)
                .frame(width: 34, height: 34)
                .background(favorite ? MMDesign.ink : Color.black.opacity(0.45),
                            in: Circle())
                .mmMinimumTouchTarget()
                .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle(scale: 0.92))
        .accessibilityLabel(favorite ? "已追剧，点按取消" : "追剧")
    }

    private func metaLine(_ feedItem: ShortDramaFeedItem) -> String {
        if let watched = ShortDramaFormPolicy.watchedText(
            episodeTitle: historyRecord(feedItem)?.episodeTitle,
            totalEpisodes: feedItem.totalEpisodes) {
            return watched
        }
        let parts = [feedItem.item.typeName, feedItem.source.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "短剧" : parts.joined(separator: " · ")
    }

    private func cardAccessibilityLabel(_ feedItem: ShortDramaFeedItem,
                                        rank: Int?) -> String {
        var parts: [String] = []
        if let rank { parts.append("热门第\(rank)名") }
        parts.append("短剧")
        parts.append(feedItem.item.title)
        if let badge = ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: feedItem.totalEpisodes,
            remarks: feedItem.item.remarks) {
            parts.append(badge)
        }
        if let watched = ShortDramaFormPolicy.watchedText(
            episodeTitle: historyRecord(feedItem)?.episodeTitle,
            totalEpisodes: feedItem.totalEpisodes) {
            parts.append(watched)
        }
        parts.append(feedItem.source.name)
        return parts.joined(separator: "，")
    }

    private func infoSheet(_ feedItem: ShortDramaFeedItem) -> some View {
        ShortDramaInfoSheet(
            feedItem: feedItem,
            watchedThroughIndex: ShortDramaFormPolicy.watchedEpisodeIndex(
                episodeTitle: historyRecord(feedItem)?.episodeTitle),
            isFavorite: isFavorite(feedItem),
            onPlay: { onSelect(feedItem) },
            onSelectEpisode: onSelectEpisode.map { handler in
                { index in handler(feedItem, index) }
            },
            onToggleFavorite: { toggleFavorite(feedItem) })
    }

    // MARK: 数据

    private func isFavorite(_ feedItem: ShortDramaFeedItem) -> Bool {
        store.isFavorite(item: feedItem.item, sourceId: feedItem.source.id)
    }

    @discardableResult
    private func toggleFavorite(_ feedItem: ShortDramaFeedItem) -> Bool {
        store.toggleFavorite(item: feedItem.item, source: feedItem.source)
    }

    private func historyRecord(_ feedItem: ShortDramaFeedItem) -> HistoryRecord? {
        store.historyRecord(itemId: feedItem.item.id,
                            sourceId: feedItem.source.id)
    }

    /// 已看进度条比例：历史秒数/总时长；无历史或时长未知不画，
    /// 不拿集号/总集数冒充播放进度。
    private func watchedProgress(_ feedItem: ShortDramaFeedItem) -> CGFloat? {
        guard let record = historyRecord(feedItem),
              record.durationSeconds > 0, record.positionSeconds > 0 else {
            return nil
        }
        return CGFloat(min(max(record.positionSeconds / record.durationSeconds,
                               0), 1))
    }

    @MainActor
    private func loadFirst() async {
        guard !isLoading else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false; hasLoaded = true }
        do {
            // 与 Feed 同口径（A03）：首批为空自动续拉后续批次；
            // 耗尽仍为空且已有海报时保留旧列表，不清空选片页。
            var page = try await provider.loadFeed(cursor: nil)
            var fetchAttempts = 1
            while true {
                switch ShortDramaFeedLogic.emptyFirstPageAction(
                    itemCount: page.items.count,
                    nextCursor: page.nextCursor,
                    hasExistingItems: !loadedItems.isEmpty,
                    fetchAttempts: fetchAttempts) {
                case .fetchNext(let cursor):
                    page = try await provider.loadFeed(cursor: cursor)
                    fetchAttempts += 1
                case .preserveExisting:
                    return
                case .showEmpty:
                    loadedItems = []
                    nextCursor = nil
                    return
                case .usePage:
                    break
                }
                if !page.items.isEmpty { break }
            }
            loadedItems = page.items
            nextCursor = page.nextCursor
        } catch {
            if loadedItems.isEmpty {
                loadError = "短剧供给暂时没回来，下拉或点重试再试。"
            }
        }
    }

    @MainActor
    private func loadMore() async {
        guard !isLoadingMore, let cursor = nextCursor else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await provider.loadFeed(cursor: cursor)
            loadedItems = ShortDramaPosterBrowseLogic.merge(
                existing: loadedItems, incoming: page.items)
            nextCursor = page.nextCursor
        } catch {
            // 加载更多失败保留已有内容，不打断选片；下次上拉可重试。
        }
    }
}
