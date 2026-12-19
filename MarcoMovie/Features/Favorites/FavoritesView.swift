import SwiftUI

/// 收藏页：收藏与观看历史两个分段，支持滑动删除；点条目进详情（源已删则仅展示）。
struct FavoritesView: View {
    @EnvironmentObject private var store: AppStore
    @State private var segment = 0 // 0 收藏 / 1 历史

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("类型", selection: $segment) {
                    Text("收藏").tag(0)
                    Text("历史").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Theme.spacingL)
                .padding(.vertical, Theme.spacingM)

                if segment == 0 {
                    favoritesList
                } else {
                    historyList
                }
            }
            .navigationTitle("收藏")
            .mmNavigationBar()
            .mmPageBackground()
            .toolbar {
                if segment == 1 && !store.history.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("清空历史", role: .destructive) {
                            store.clearHistory()
                        }
                    }
                }
            }
        }
    }

    // MARK: - 收藏

    private var favoritesList: some View {
        Group {
            if store.favorites.isEmpty {
                EmptyStateView(title: "还没有收藏",
                               message: "在详情页点星标即可收藏。",
                               systemImage: "star")
            } else {
                List {
                    ForEach(store.favorites) { record in
                        row(item: record.item,
                            sourceId: record.sourceId,
                            sourceName: record.sourceName,
                            subtitle: nil)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            store.deleteFavorite(id: store.favorites[index].id)
                        }
                    }
                }
                .listStyle(.plain)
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
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            store.deleteHistory(id: store.history[index].id)
                        }
                    }
                }
                .listStyle(.plain)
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
            PosterView(urlString: item.posterURL)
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
        .padding(.vertical, Theme.spacingXS)
    }
}
