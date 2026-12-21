import SwiftUI

/// 收藏页：收藏与观看历史两个分段，支持滑动删除；点条目进详情（源已删则仅展示）。
struct FavoritesView: View {
    var initialSegment = 0 // 截图验证直达历史分段用
    private var externalSegment: Binding<Int>?
    @EnvironmentObject private var store: AppStore
    @State private var localSegment: Int
    @State private var showClearHistoryConfirm = false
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

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MMRootHeader(title: segment == 0 ? "收藏" : "历史") {
                    if segment == 1 && !store.history.isEmpty {
                        Button("清空") { showClearHistoryConfirm = true }
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(MMDesign.danger)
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
            .navigationBarHidden(true)
            .mmPageBackground()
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

    // MARK: - 收藏

    private var favoritesList: some View {
        Group {
            if store.favorites.isEmpty {
                EmptyStateView(title: "还没有收藏",
                               message: "在详情页点心形即可收藏。",
                               systemImage: "heart")
            } else {
                List {
                    ForEach(store.favorites) { record in
                        row(item: record.item,
                            sourceId: record.sourceId,
                            sourceName: record.sourceName,
                            subtitle: nil)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                        .listRowSeparatorTint(MMDesign.hairline)
                    }
                    .onDelete { offsets in
                        let ids = offsets.compactMap { idx in
                            store.favorites.indices.contains(idx) ? store.favorites[idx].id : nil
                        }
                        store.performBatch { ids.forEach(store.deleteFavorite) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    // MARK: - 历史

    private var historyList: some View {
        Group {
            if store.history.isEmpty {
                EmptyStateView(title: "还没有观看历史",
                               message: "播放过的内容会出现在这里。",
                               systemImage: "clock")
            } else {
                List {
                    ForEach(store.history) { record in
                        row(item: record.item,
                            sourceId: record.sourceId,
                            sourceName: record.sourceName,
                            subtitle: historySubtitle(record))
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                        .listRowSeparatorTint(MMDesign.hairline)
                    }
                    .onDelete { offsets in
                        let ids = offsets.compactMap { idx in
                            store.history.indices.contains(idx) ? store.history[idx].id : nil
                        }
                        store.performBatch { ids.forEach(store.deleteHistory) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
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

    // MARK: - 行

    @ViewBuilder
    private func row(item: MediaItem, sourceId: UUID, sourceName: String, subtitle: String?) -> some View {
        if let source = store.source(byId: sourceId) {
            NavigationLink {
                DetailView(item: item, source: source)
            } label: {
                rowContent(item: item, sourceName: sourceName, subtitle: subtitle, sourceDeleted: false)
            }
        } else {
            rowContent(item: item, sourceName: sourceName, subtitle: subtitle, sourceDeleted: true)
        }
    }

    private func rowContent(item: MediaItem, sourceName: String, subtitle: String?, sourceDeleted: Bool) -> some View {
        HStack(spacing: Theme.spacingM) {
            PosterView(urlString: item.posterURL, maxPixel: 180)
                .frame(width: 52)
            VStack(alignment: .leading, spacing: Theme.spacingXS) {
                Text(item.title)
                    .font(Theme.cardTitleFont)
                    .foregroundColor(Theme.primaryText)
                    .lineLimit(1)
                if let subtitle = subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Theme.captionFont)
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                }
                Text(sourceDeleted ? "\(sourceName)（源已删除）" : sourceName)
                    .font(Theme.captionFont)
                    .foregroundColor(sourceDeleted ? Theme.accent : Theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.vertical, 6)
    }
}
