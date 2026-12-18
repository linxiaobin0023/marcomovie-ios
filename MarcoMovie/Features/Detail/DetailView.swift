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
    @State private var reversedEpisodes = false
    /// 解析失败待换线路重试的集（标题 + 失败线路名）。
    @State private var failedEpisode: (title: String, lineName: String)? = nil

    private struct PlayerPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
        let episodeTitle: String
        let resumePosition: Double
    }

    /// 历史记录（选集记忆/续播）。
    private var historyRecord: HistoryRecord? {
        store.historyRecord(itemId: item.id, sourceId: source.id)
    }

    /// 某集的续播点：同集、进度>10s 且未看完（<95%）才续播。
    private func resumePosition(forEpisodeTitle title: String) -> Double {
        guard let record = historyRecord, record.episodeTitle == title,
              record.positionSeconds > 10 else { return 0 }
        if record.durationSeconds > 0,
           record.positionSeconds / record.durationSeconds > 0.95 {
            return 0
        }
        return record.positionSeconds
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
            if let failed = failedEpisode, let fallback = fallbackEpisode(for: failed) {
                Button("换「\(fallback.line.name)」重试") {
                    errorMessage = nil
                    failedEpisode = nil
                    Task { await play(fallback.episode, lineName: fallback.line.name) }
                }
            }
            Button("好", role: .cancel) {
                errorMessage = nil
                failedEpisode = nil
            }
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(item: $presentation) { presentation in
            PlayerView(title: presentation.title,
                       result: presentation.result,
                       resumePosition: presentation.resumePosition) { position, duration in
                store.updateHistoryProgress(itemId: displayItem.id,
                                            sourceId: source.id,
                                            episodeTitle: presentation.episodeTitle,
                                            positionSeconds: position,
                                            durationSeconds: duration)
            }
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
                    HStack(spacing: Theme.spacingS) {
                        Button {
                            store.toggleFavorite(item: displayItem, source: source)
                        } label: {
                            Label(isFavorite ? "已收藏" : "收藏",
                                  systemImage: isFavorite ? "star.fill" : "star")
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)

                        if let record = historyRecord,
                           let target = episode(matchingTitle: record.episodeTitle) {
                            Button {
                                Task { await play(target.episode, lineName: target.line.name) }
                            } label: {
                                Label(continueLabel(record), systemImage: "play.fill")
                                    .lineLimit(1)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .disabled(resolvingEpisodeId != nil)
                        }
                    }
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
            HStack {
                SectionHeader(title: line.name, subtitle: "\(line.episodes.count) 集")
                if line.episodes.count > 20 {
                    Button(reversedEpisodes ? "正序" : "倒序") {
                        reversedEpisodes.toggle()
                    }
                    .font(Theme.captionFont)
                    .padding(.trailing, Theme.spacingL)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 140), spacing: Theme.spacingS)],
                      spacing: Theme.spacingS) {
                ForEach(reversedEpisodes ? Array(line.episodes.reversed()) : line.episodes) { episode in
                    Button {
                        Task { await play(episode, lineName: line.name) }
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
                        .foregroundColor(isLastWatched(episode) ? Theme.accent : Theme.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 6)
                        .background(Theme.secondaryBackground)
                        .cornerRadius(8)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Theme.accent, lineWidth: isLastWatched(episode) ? 1.5 : 0)
                        )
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

    private func isLastWatched(_ episode: PlayEpisode) -> Bool {
        historyRecord?.episodeTitle == episode.title
    }

    private func continueLabel(_ record: HistoryRecord) -> String {
        let resume = resumePosition(forEpisodeTitle: record.episodeTitle)
        return resume > 0
            ? "继续 \(record.episodeTitle) \(PlayerView.formatTime(resume))"
            : "继续 \(record.episodeTitle)"
    }

    /// 在全部线路里按集名找集（继续观看用，取第一条命中的线路）。
    private func episode(matchingTitle title: String) -> (line: PlayLine, episode: PlayEpisode)? {
        guard let detail else { return nil }
        for line in detail.lines {
            if let episode = line.episodes.first(where: { $0.title == title }) {
                return (line, episode)
            }
        }
        return nil
    }

    /// 解析失败的换线路候选：其他线路里同名集。
    private func fallbackEpisode(for failed: (title: String, lineName: String))
        -> (line: PlayLine, episode: PlayEpisode)? {
        guard let detail else { return nil }
        for line in detail.lines where line.name != failed.lineName {
            if let episode = line.episodes.first(where: { $0.title == failed.title }) {
                return (line, episode)
            }
        }
        return nil
    }

    private func play(_ episode: PlayEpisode, lineName: String) async {
        resolvingEpisodeId = episode.id
        defer { resolvingEpisodeId = nil }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.play(config: source, episode: episode)
            AppLogger.shared.log("DETAIL", "解析播放地址成功: \(displayItem.title) \(episode.title) -> \(result.url)")
            let resume = resumePosition(forEpisodeTitle: episode.title)
            store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title)
            presentation = PlayerPresentation(title: "\(displayItem.title) \(episode.title)",
                                              result: result,
                                              episodeTitle: episode.title,
                                              resumePosition: resume)
        } catch {
            AppLogger.shared.log("DETAIL", "解析播放地址失败 \(episode.title): \(error.localizedDescription)")
            failedEpisode = (episode.title, lineName)
            errorMessage = error.localizedDescription
        }
    }
}
