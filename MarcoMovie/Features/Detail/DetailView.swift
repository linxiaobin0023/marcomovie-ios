import SwiftUI

/// 详情页：条目信息、线路/剧集列表、收藏；点剧集经引擎解析后 sheet 打开播放器。
/// PlayerView 由播放器层提供，init 签名 PlayerView(title: String, result: PlayResult)。
struct DetailView: View {
    let item: MediaItem
    let source: SourceConfig

    @EnvironmentObject private var store: AppStore

    @State private var detail: MediaDetail? = nil
    @State private var isLoading = false
    @State private var resolvingEpisodeId: String? = nil
    @State private var errorMessage: String? = nil
    @State private var presentation: PlayerPresentation? = nil

    private struct PlayerPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
    }

    private var displayItem: MediaItem { detail?.item ?? item }
    private var isFavorite: Bool { store.isFavorite(item: item, sourceId: source.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingL) {
                header
                if isLoading && detail == nil {
                    LoadingView(message: "加载详情…")
                        .frame(minHeight: 200)
                } else if let detail = detail {
                    if detail.lines.isEmpty {
                        EmptyStateView(title: "暂无播放线路",
                                       message: "该条目没有返回可播放的线路。",
                                       systemImage: "play.slash")
                            .frame(minHeight: 200)
                    } else {
                        ForEach(detail.lines) { line in
                            lineSection(line)
                        }
                    }
                }
            }
            .padding(.vertical, Theme.spacingL)
        }
        .navigationTitle(displayItem.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    store.toggleFavorite(item: displayItem, source: source)
                } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .foregroundColor(isFavorite ? Theme.accent : Theme.primaryText)
                }
            }
        }
        .alert("出错了", isPresented: errorBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(item: $presentation) { presentation in
            PlayerView(title: presentation.title, result: presentation.result)
        }
        .task {
            await loadDetail()
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    // MARK: - 头部信息

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            HStack(alignment: .top, spacing: Theme.spacingM) {
                PosterView(urlString: displayItem.posterURL)
                    .frame(width: 110)
                VStack(alignment: .leading, spacing: Theme.spacingS) {
                    Text(displayItem.title)
                        .font(Theme.titleFont)
                        .foregroundColor(Theme.primaryText)
                    if let meta = metaLine {
                        Text(meta)
                            .font(Theme.captionFont)
                            .foregroundColor(Theme.secondaryText)
                    }
                    if let remarks = displayItem.remarks, !remarks.isEmpty {
                        Text(remarks)
                            .font(Theme.captionFont)
                            .foregroundColor(Theme.accent)
                    }
                    Text("来源：\(source.name)")
                        .font(Theme.captionFont)
                        .foregroundColor(Theme.secondaryText)
                    Button {
                        store.toggleFavorite(item: displayItem, source: source)
                    } label: {
                        Label(isFavorite ? "已收藏" : "收藏",
                              systemImage: isFavorite ? "star.fill" : "star")
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                }
                Spacer()
            }
            if let description = displayItem.description, !description.isEmpty {
                Text(description)
                    .font(Theme.bodyFont)
                    .foregroundColor(Theme.primaryText)
            }
        }
        .padding(.horizontal, Theme.spacingL)
    }

    private var metaLine: String? {
        let parts = [displayItem.year, displayItem.area, displayItem.typeName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - 线路与剧集

    private func lineSection(_ line: PlayLine) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            SectionHeader(title: line.name, subtitle: "\(line.episodes.count) 集")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 140), spacing: Theme.spacingS)],
                      spacing: Theme.spacingS) {
                ForEach(line.episodes) { episode in
                    Button {
                        Task { await play(episode) }
                    } label: {
                        HStack(spacing: 4) {
                            if resolvingEpisodeId == episode.id {
                                ProgressView()
                                    .scaleEffect(0.7)
                            }
                            Text(episode.title)
                                .font(.subheadline)
                                .lineLimit(1)
                        }
                        .foregroundColor(Theme.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 6)
                        .background(Theme.secondaryBackground)
                        .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                    .disabled(resolvingEpisodeId != nil)
                }
            }
            .padding(.horizontal, Theme.spacingL)
        }
    }

    // MARK: - 引擎调用

    private func loadDetail() async {
        guard detail == nil else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            detail = try await engine.detail(config: source, itemId: item.id)
            AppLogger.shared.log("DETAIL", "\(item.title) 详情加载完成: 线路 \(detail?.lines.count ?? 0)")
        } catch {
            AppLogger.shared.log("DETAIL", "\(item.title) 详情加载失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    private func play(_ episode: PlayEpisode) async {
        resolvingEpisodeId = episode.id
        defer { resolvingEpisodeId = nil }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.play(config: source, episode: episode)
            AppLogger.shared.log("DETAIL", "解析播放地址成功: \(displayItem.title) \(episode.title) -> \(result.url)")
            store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title)
            presentation = PlayerPresentation(title: "\(displayItem.title) \(episode.title)", result: result)
        } catch {
            AppLogger.shared.log("DETAIL", "解析播放地址失败 \(episode.title): \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }
}
