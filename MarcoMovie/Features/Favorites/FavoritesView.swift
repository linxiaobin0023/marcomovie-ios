import SwiftUI

/// 收藏/历史总页的打开形态判定（徽标与点按分流共用同一结果）。
/// 历史以播放模式打标为准：标短剧一律短剧形态（普通源弱信号
/// 也不漏）；标影视仍按条目形态判定，已确认短剧形态不因入口
/// 不同改走影视详情。收藏无打标，保持既有形态判定。
enum FavoritesOpenFormPolicy {
    static func isShortDrama(item: MediaItem,
                             source: SourceConfig?,
                             historyRecord: HistoryRecord?) -> Bool {
        if historyRecord?.playbackMode == .shortDrama {
            return true
        }
        return ShortDramaIsolationPolicy.isShortDramaForm(
            item: item, source: source)
    }
}

/// 收藏页：收藏与观看历史两个分段，跨源合并展示（治理层 CrossSourceLibrary）。
/// - 顶部 facet 筛选条：全部 / 各现存源 / 已删除的源（仅多于一个面时出现）。
/// - 列表按加入/最近观看时间倒序，滑动删除按展示序映射 id。
/// - 点击走 openDecision：现存源先切当前源再按形态分流（短剧条目
///   打徽标进短剧形态续播、影视条目进详情）；失效源（已删除/停用/
///   引擎待接入）不进死详情，跳聚合搜索找同名。
struct FavoritesView: View {
    var initialSegment = 0 // 截图验证直达历史分段用
    private var externalSegment: Binding<Int>?
    @EnvironmentObject private var store: AppStore
    @State private var localSegment: Int
    @State private var showClearHistoryConfirm = false
    @State private var favoriteFacet: FacetSelection = .all
    @State private var historyFacet: FacetSelection = .all
    @State private var detailTarget: DetailTarget?
    @State private var shortTarget: ShortDramaModeTarget?
    @State private var orphanTarget: OrphanTarget?

    init(initialSegment: Int = 0, externalSegment: Binding<Int>? = nil) {
        self.initialSegment = initialSegment
        self.externalSegment = externalSegment
        _localSegment = State(initialValue: externalSegment?.wrappedValue ?? initialSegment)
    }

    private var segment: Int {
        externalSegment?.wrappedValue ?? localSegment
    }

    private var segmentBinding: Binding<Int> {
        externalSegment ?? $localSegment
    }

    /// facet 选择：all 不过滤 / source 只看该源 / orphan 只看失效源集合。
    private enum FacetSelection: Equatable {
        case all
        case source(UUID)
        case orphan

        /// 治理层过滤参数：外层 nil 不过滤，内层 nil 只看失效源。
        var filter: UUID?? {
            switch self {
            case .all: return nil
            case .source(let id): return .some(id)
            case .orphan: return .some(nil)
            }
        }
    }

    private struct DetailTarget: Identifiable, Hashable {
        let item: MediaItem
        let sourceId: UUID
        var id: String { "\(sourceId.uuidString)|\(item.id)" }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    }

    private struct OrphanTarget: Identifiable {
        let keyword: String
        var id: String { keyword }
    }

    /// 现存源 = 启用且引擎可用；其余（已删除/停用/待接入）按失效源治理。
    private var existingSourceIds: Set<UUID> {
        Set(store.sources.filter { $0.enabled && $0.isEngineReady }.map(\.id))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MMRootHeader(title: segment == 0 ? "收藏" : "历史") {
                    if segment == 1 && !store.history.isEmpty {
                        Button("清空") { showClearHistoryConfirm = true }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(MMDesign.danger)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .accessibilityLabel("清空全部观看历史")
                            .accessibilityHint("清空前会再次确认")
                    }
                }
                MMSegmented(options: [(0, "收藏"), (1, "历史")], selection: segmentBinding)
                    .padding(.horizontal, MMDesign.Space.page)
                    .padding(.top, 8)
                    .padding(.bottom, 12)

                Group {
                    if segment == 0 {
                        favoritesList.transition(.mmStateSwap)
                    } else {
                        historyList.transition(.mmStateSwap)
                    }
                }
                .mmAnimation(MMDesign.Motion.spring, value: segment)
                .mmAnimation(MMDesign.Motion.spring, value: store.favorites.isEmpty)
                .mmAnimation(MMDesign.Motion.spring, value: store.history.isEmpty)
            }
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
            .background(MMDesign.bgCanvas.ignoresSafeArea())
            .navigationBarHidden(true)
            .mmShowTabBar() // 根页恢复底栏（详情返回/切 Tab 落根自愈）
            .mmPageBackground()
            .background {
                NavigationLink(isActive: Binding(get: { detailTarget != nil }, set: { if !$0 { detailTarget = nil } })) {
                    if let target = detailTarget, let source = store.source(byId: target.sourceId) {
                        DetailView(item: target.item, source: source)
                    } else {
                        EmptyStateView(title: "源已删除", message: "这个条目所属的源已不存在。", systemImage: "antenna.radiowaves.left.and.right.slash")
                    }
                } label: { EmptyView() }.hidden()
                NavigationLink(isActive: Binding(get: { orphanTarget != nil }, set: { if !$0 { orphanTarget = nil } })) {
                    if let target = orphanTarget { SearchView(initialKeyword: target.keyword, embedded: true) }
                } label: { EmptyView() }.hidden()
            }
            .fullScreenCover(item: $shortTarget) { target in
                ShortDramaModeCover(target: target)
            }
            .confirmationDialog("清空全部观看历史？",
                                isPresented: $showClearHistoryConfirm,
                                titleVisibility: .visible) {
                Button("清空历史", role: .destructive) {
                    store.clearHistory()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("共 \(store.history.count) 条，清空后无法恢复（收藏不受影响）。")
            }
        }
    }

    // MARK: - facet 筛选条

    /// 选中面已消失（源被删/该面条目删空）时回落「全部」，不留假空态。
    private func effectiveSelection(_ selection: FacetSelection,
                                    facets: [SourceFacet]) -> FacetSelection {
        switch selection {
        case .all:
            return .all
        case .source(let id):
            return facets.contains { $0.sourceId == id } ? selection : .all
        case .orphan:
            return facets.contains { $0.sourceId == nil } ? selection : .all
        }
    }

    @ViewBuilder
    private func facetBar(facets: [SourceFacet], total: Int,
                          selection: FacetSelection,
                          onSelect: @escaping (FacetSelection) -> Void) -> some View {
        if facets.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    MMChip(title: "全部 \(total)", isSelected: selection == .all) {
                        onSelect(.all)
                    }
                    ForEach(facets) { facet in
                        let facetSelection: FacetSelection =
                            facet.sourceId.map(FacetSelection.source) ?? .orphan
                        MMChip(title: "\(facet.sourceName) \(facet.count)",
                               isSelected: selection == facetSelection) {
                            onSelect(facetSelection)
                        }
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            }
            .padding(.bottom, 8)
        }
    }

    // MARK: - 收藏

    private var favoritesList: some View {
        let facets = CrossSourceLibrary.favoriteFacets(
            store.favorites, existingSourceIds: existingSourceIds)
        let selection = effectiveSelection(favoriteFacet, facets: facets)
        let displayed = CrossSourceLibrary.mergedFavorites(
            store.favorites, filterSourceId: selection.filter)
        return Group {
            if store.favorites.isEmpty {
                EmptyStateView(title: "还没有收藏",
                               message: "在详情页点心形即可收藏。",
                               systemImage: "heart")
            } else {
                VStack(spacing: 0) {
                    facetBar(facets: facets, total: store.favorites.count,
                             selection: selection) { favoriteFacet = $0 }
                    List {
                        ForEach(displayed) { record in
                            row(item: record.item,
                                sourceName: record.sourceName,
                                subtitle: nil,
                                decision: CrossSourceLibrary.openDecision(
                                    for: record,
                                    existingSourceIds: existingSourceIds,
                                    currentSourceId: store.currentSource?.id),
                                deleteAction: { store.deleteFavorite(id: record.id) })
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                            .listRowSeparatorTint(MMDesign.hairline)
                        }
                        .onDelete { offsets in
                            let ids = offsets.compactMap { idx in
                                displayed.indices.contains(idx) ? displayed[idx].id : nil
                            }
                            store.performBatch { ids.forEach(store.deleteFavorite) }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) {
                        Color.clear.frame(height: MMDesign.Layout.pageBottomInset)
                    }
                }
            }
        }
    }

    // MARK: - 历史

    private var historyList: some View {
        let facets = CrossSourceLibrary.historyFacets(
            store.history, existingSourceIds: existingSourceIds)
        let selection = effectiveSelection(historyFacet, facets: facets)
        let displayed = CrossSourceLibrary.mergedHistory(
            store.history, filterSourceId: selection.filter)
        return Group {
            if store.history.isEmpty {
                EmptyStateView(title: "还没有观看历史",
                               message: "播放过的内容会出现在这里。",
                               systemImage: "clock")
            } else {
                VStack(spacing: 0) {
                    facetBar(facets: facets, total: store.history.count,
                             selection: selection) { historyFacet = $0 }
                    List {
                        ForEach(displayed) { record in
                            row(item: record.item,
                                sourceName: record.sourceName,
                                subtitle: historySubtitle(record),
                                historyRecord: record,
                                decision: CrossSourceLibrary.openDecision(
                                    for: record,
                                    existingSourceIds: existingSourceIds,
                                    currentSourceId: store.currentSource?.id),
                                deleteAction: { store.deleteHistory(id: record.id) })
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                            .listRowSeparatorTint(MMDesign.hairline)
                        }
                        .onDelete { offsets in
                            let ids = offsets.compactMap { idx in
                                displayed.indices.contains(idx) ? displayed[idx].id : nil
                            }
                            store.performBatch { ids.forEach(store.deleteHistory) }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) {
                        Color.clear.frame(height: MMDesign.Layout.pageBottomInset)
                    }
                }
            }
        }
    }

    private func historySubtitle(_ record: HistoryRecord) -> String {
        var parts = [record.episodeTitle]
        if record.durationSeconds > 0 {
            let percent = Int(min(max(record.positionSeconds / record.durationSeconds, 0), 1) * 100)
            parts.append("已看 \(percent)%")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 行与点击决策

    /// 视图只执行治理层决策：切源后按形态分流（短剧进短剧
    /// 形态续播、影视进详情），或失效源走聚合搜索找同名。
    private func execute(_ decision: CrossSourceOpenDecision, item: MediaItem,
                         historyRecord: HistoryRecord?,
                         isShortDrama: Bool) {
        switch decision {
        case .open(let sourceId, let needsSwitch):
            if needsSwitch {
                store.currentSourceId = sourceId
            }
            if let source = store.source(byId: sourceId),
               isShortDrama {
                shortTarget = ShortDramaModeTarget.make(
                    item: item, source: source,
                    history: historyRecord ?? store.historyRecord(
                        itemId: item.id, sourceId: sourceId))
            } else {
                detailTarget = DetailTarget(item: item, sourceId: sourceId)
            }
        case .orphanFallback(let keyword, _):
            orphanTarget = OrphanTarget(keyword: keyword)
        }
    }

    private func rowAccessibilityLabel(item: MediaItem, sourceName: String,
                                       subtitle: String?, isOrphan: Bool,
                                       isShortDrama: Bool) -> String {
        var parts = [isShortDrama ? "短剧" : nil, item.title]
            .compactMap { $0 }
        if let subtitle, !subtitle.isEmpty { parts.append(subtitle) }
        parts.append(isOrphan ? "\(sourceName)，源已失效" : sourceName)
        return parts.joined(separator: "，")
    }

    private func row(item: MediaItem, sourceName: String, subtitle: String?,
                     historyRecord: HistoryRecord? = nil,
                     decision: CrossSourceOpenDecision,
                     deleteAction: @escaping () -> Void) -> some View {
        let isOrphan: Bool
        if case .orphanFallback = decision { isOrphan = true } else { isOrphan = false }
        // 短剧形态明示：追剧收藏与影视收藏在同一列表可区分；
        // 历史合并播放模式打标，判定结果同时供徽标与点按分流。
        let source: SourceConfig? = {
            if case .open(let sourceId, _) = decision {
                return store.source(byId: sourceId)
            }
            return nil
        }()
        let isShortDrama = FavoritesOpenFormPolicy.isShortDrama(
            item: item, source: source, historyRecord: historyRecord)
        return Button {
            execute(decision, item: item, historyRecord: historyRecord,
                    isShortDrama: isShortDrama)
        } label: {
            HStack(spacing: Theme.spacingM) {
                PosterView(urlString: item.posterURL, maxPixel: 180)
                    .frame(width: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.spacingXS) {
                    if isShortDrama { ShortDramaBadge() }
                    Text(item.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle = subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundColor(MMDesign.textSecondary)
                            .lineLimit(2)
                    }
                    Text(isOrphan ? "\(sourceName)（源已失效）" : sourceName)
                        .font(.caption)
                        .foregroundColor(isOrphan ? MMDesign.textPrimary : MMDesign.textSecondary)
                        .lineLimit(2)
                }
                Spacer()
                if isOrphan {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption.weight(.medium))
                        Text("找同名")
                            .font(.caption)
                    }
                    .foregroundColor(MMDesign.textPrimary)
                    .accessibilityHidden(true)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(MMDesign.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 6)
            .frame(minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rowAccessibilityLabel(
            item: item, sourceName: sourceName, subtitle: subtitle,
            isOrphan: isOrphan, isShortDrama: isShortDrama))
        .accessibilityHint(isOrphan ? "源已失效，打开聚合搜索找同名"
                           : isShortDrama ? "打开短剧" : "打开详情")
        .accessibilityAction(named: "删除") { deleteAction() }
    }
}
