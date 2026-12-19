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
    @State private var selectedLineIndex = 0
    /// 解析失败待换线路重试的集（标题 + 失败线路名）。
    @State private var failedEpisode: (title: String, lineName: String)? = nil
    /// TMDB 元数据（用户填了 Key 才查）。
    @State private var tmdb: TMDBMetadata? = nil
    @State private var showAIQA = false

    private struct PlayerPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
        let episodeTitle: String
        let resumePosition: Double
        let lineIndex: Int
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
                if let tmdb = tmdb {
                    tmdbSection(tmdb)
                }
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
                        linesPicker(detail)
                        if detail.lines.indices.contains(selectedLineIndex) {
                            lineSection(detail.lines[selectedLineIndex])
                        }
                    }
                }
            }
            .padding(.bottom, 110)
        }
        .navigationTitle(displayItem.title)
        .navigationBarTitleDisplayMode(.inline)
        .mmPageBackground()
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    store.toggleFavorite(item: displayItem, source: source)
                } label: {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .foregroundColor(Theme.primaryText)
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
        .sheet(isPresented: $showAIQA) {
            AIQAView(title: displayItem.title,
                     overview: displayItem.description ?? tmdb?.overview,
                     meta: metaLine)
        }
        .sheet(item: $presentation) { presentation in
            PlayerView(
                title: presentation.title,
                result: presentation.result,
                resumePosition: presentation.resumePosition,
                onProgress: { episodeTitle, position, duration in
                    store.updateHistoryProgress(itemId: displayItem.id,
                                                sourceId: source.id,
                                                episodeTitle: episodeTitle,
                                                positionSeconds: position,
                                                durationSeconds: duration)
                },
                mediaTitle: displayItem.title,
                onNextEpisode: nextEpisodeAction(after: presentation),
                hasNextEpisode: hasNextEpisode(after: presentation),
                lines: detail?.lines ?? [],
                initialLineIndex: presentation.lineIndex,
                initialEpisodeTitle: presentation.episodeTitle,
                onResolveEpisode: { line, episode in
                    let engine = EngineRegistry.shared.engine(for: source)
                    let resolved = try await engine.play(config: source, episode: episode)
                    store.recordHistory(item: displayItem, source: source,
                                        episodeTitle: episode.title)
                    AppLogger.shared.log("DETAIL", "播放器内切换 \(line.name) \(episode.title)")
                    return resolved
                })
        }
        .task {
            await loadDetail()
            if TMDBService.isEnabled {
                tmdb = await TMDBService.search(title: displayItem.title,
                                                year: displayItem.year)
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    // MARK: - 头部信息

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 沉浸头图：海报全宽 + 渐隐入页面底
            ZStack(alignment: .bottomLeading) {
                if let urlString = displayItem.posterURL ?? tmdb?.posterURL,
                   let url = URL(string: urlString) {
                    AsyncImage(url: url) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: { MMDesign.bgSubtle }
                    .frame(height: 460)
                    .frame(maxWidth: .infinity)
                    .clipped()
                } else {
                    MMDesign.bgSubtle.frame(height: 300)
                }
                LinearGradient(
                    colors: [.black.opacity(0.22), .clear, .clear, MMDesign.bgCanvas],
                    startPoint: .top, endPoint: .bottom)
                .frame(height: 460)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(displayItem.title)
                    .font(MMDesign.Typography.detailTitle)
                    .tracking(-1.3)
                    .foregroundColor(Theme.primaryText)
                if let meta = metaLine {
                    Text(meta)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(Theme.tertiaryText)
                        .padding(.top, 10)
                }
                HStack(spacing: 12) {
                    if let record = historyRecord,
                       let target = episode(matchingTitle: record.episodeTitle) {
                        Button {
                            Task { await play(target.episode, lineName: target.line.name) }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                Text(continueLabel(record)).lineLimit(1)
                            }
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(MMDesign.onInk)
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(MMDesign.ink)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(MMPressStyle())
                        .disabled(resolvingEpisodeId != nil)
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                            Text("选集播放")
                        }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(MMDesign.onInk)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(MMDesign.ink)
                        .clipShape(Capsule())
                    }
                    Button {
                        store.toggleFavorite(item: displayItem, source: source)
                    } label: {
                        Image(systemName: isFavorite ? "heart.fill" : "heart")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundColor(Theme.primaryText)
                            .frame(width: 54, height: 54)
                            .mmGlass(radius: 27)
                    }
                    .buttonStyle(MMPressStyle(scale: 0.92))
                    if AIService.isEnabled {
                        Button {
                            showAIQA = true
                        } label: {
                            Image(systemName: "sparkles")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundColor(Theme.primaryText)
                                .frame(width: 54, height: 54)
                                .mmGlass(radius: 27)
                        }
                        .buttonStyle(MMPressStyle(scale: 0.92))
                        .accessibilityLabel("问 AI")
                    }
                }
                .padding(.top, 22)
                if let description = displayItem.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 15))
                        .lineSpacing(6)
                        .foregroundColor(Theme.secondaryText)
                        .padding(.top, 22)
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, -64)
        }
    }

    private func linesPicker(_ detail: MediaDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "线路", subtitle: "自动选最快的")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(detail.lines.enumerated()), id: \.offset) { index, line in
                        Button {
                            selectedLineIndex = index
                        } label: {
                            HStack(spacing: 7) {
                                if selectedLineIndex != index {
                                    Circle().fill(MMDesign.success)
                                        .frame(width: 6, height: 6)
                                }
                                Text(line.name)
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundColor(selectedLineIndex == index
                                             ? MMDesign.onInk : Theme.secondaryText)
                            .frame(height: 38)
                            .padding(.horizontal, 16)
                            .background(selectedLineIndex == index ? MMDesign.ink : Color.clear)
                            .clipShape(Capsule())
                            .modifier(LineGlass(isSelected: selectedLineIndex == index))
                        }
                        .buttonStyle(MMPressStyle())
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            }
        }
        .padding(.top, 30)
    }

    private struct LineGlass: ViewModifier {
        let isSelected: Bool
        func body(content: Content) -> some View {
            if isSelected { content } else { content.mmGlass(radius: 19) }
        }
    }

    // MARK: - TMDB 元数据

    private func tmdbSection(_ tmdb: TMDBMetadata) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Text("TMDB")
                    .font(Theme.captionFont.weight(.bold))
                    .foregroundColor(Theme.primaryText)
                if tmdb.rating > 0 {
                    Label(String(format: "%.1f", tmdb.rating), systemImage: "star.fill")
                        .font(Theme.captionFont)
                        .foregroundColor(Theme.primaryText)
                    Text("(\(tmdb.voteCount) 票)")
                        .font(Theme.captionFont)
                        .foregroundColor(Theme.secondaryText)
                }
                if let date = tmdb.releaseDate, !date.isEmpty {
                    Text(date)
                        .font(Theme.captionFont)
                        .foregroundColor(Theme.secondaryText)
                }
                Text(tmdb.mediaType == "tv" ? "剧集" : "电影")
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
            }
            if !tmdb.overview.isEmpty,
               (displayItem.description ?? "").isEmpty {
                Text(tmdb.overview)
                    .font(Theme.bodyFont)
                    .foregroundColor(Theme.primaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 22)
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
                SectionHeader(title: "选集", subtitle: historyRecord == nil ? "共 \(line.episodes.count) 集" : "已看 \(line.episodes.filter { isWatched($0, in: line) }.count) / \(line.episodes.count)")
                if line.episodes.count > 20 {
                    Button(reversedEpisodes ? "正序" : "倒序") {
                        reversedEpisodes.toggle()
                    }
                    .font(Theme.captionFont)
                    .padding(.trailing, MMDesign.Space.page)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                      spacing: 10) {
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
                        .foregroundColor(isLastWatched(episode) ? MMDesign.onInk : Theme.primaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(isLastWatched(episode) ? MMDesign.ink : MMDesign.bgCard)
                        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.episode))
                        .shadow(color: .black.opacity(0.05), radius: 9, x: 0, y: 3)
                    }
                    .buttonStyle(.plain)
                    .disabled(resolvingEpisodeId != nil)
                    .contextMenu {
                        Button {
                            Task { await download(episode) }
                        } label: {
                            Label("下载这一集", systemImage: "arrow.down.circle")
                        }
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
        .padding(.top, 30)
    }

    private func isWatched(_ episode: PlayEpisode, in line: PlayLine) -> Bool {
        guard let record = historyRecord,
              let idx = line.episodes.firstIndex(where: { $0.title == episode.title }),
              let last = line.episodes.firstIndex(where: { $0.title == record.episodeTitle })
        else { return false }
        return idx < last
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

    /// 当前集之后是否还有下一集（同线路）。
    private func hasNextEpisode(after presentation: PlayerPresentation) -> Bool {
        guard let detail, detail.lines.indices.contains(presentation.lineIndex) else {
            return false
        }
        let episodes = detail.lines[presentation.lineIndex].episodes
        guard let idx = episodes.firstIndex(where: { $0.title == presentation.episodeTitle })
        else { return false }
        return idx + 1 < episodes.count
    }

    /// 下一集动作（播放器内抽屉优先走 onResolveEpisode，此为兜底连播）。
    private func nextEpisodeAction(after presentation: PlayerPresentation) -> (() -> Void)? {
        guard hasNextEpisode(after: presentation), let detail else { return nil }
        let line = detail.lines[presentation.lineIndex]
        guard let idx = line.episodes.firstIndex(where: { $0.title == presentation.episodeTitle })
        else { return nil }
        let next = line.episodes[idx + 1]
        return { Task { await play(next, lineName: line.name) } }
    }

    /// 长按下载：先经引擎解析直链再入队。m3u8 为播放列表而非单文件，
    /// 明确报错不假装能下（切片下载后续 Phase）。
    private func download(_ episode: PlayEpisode) async {
        resolvingEpisodeId = episode.id
        defer { resolvingEpisodeId = nil }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.play(config: source, episode: episode)
            let lower = result.url.lowercased()
            if lower.contains(".m3u8") || result.format?.lowercased() == "m3u8" {
                errorMessage = "该集为 m3u8 切片流，暂不支持下载（切片下载开发中）。"
                return
            }
            DownloadManager.shared.enqueue(
                title: "\(displayItem.title) \(episode.title)",
                url: result.url,
                headers: result.headers)
            AppLogger.shared.log("DETAIL", "已加入下载: \(displayItem.title) \(episode.title)")
        } catch {
            errorMessage = "下载解析失败: \(error.localizedDescription)"
        }
    }

    private func play(_ episode: PlayEpisode, lineName: String) async {
        resolvingEpisodeId = episode.id
        defer { resolvingEpisodeId = nil }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            var result = try await engine.play(config: source, episode: episode)
            AppLogger.shared.log("DETAIL", "解析播放地址成功: \(displayItem.title) \(episode.title) -> \(result.url)")
            if TorrentMagnet.isMagnet(result.url) {
                // 磁力源：入 BT 队列，等元数据后边下边播。
                guard let record = TorrentManager.shared.enqueueMagnet(
                    result.url, title: "\(displayItem.title) \(episode.title)") else {
                    errorMessage = "磁力链接无效，无法播放。"
                    return
                }
                var streamURL: URL?
                for _ in 0..<120 {
                    if let url = TorrentManager.shared.streamingURL(for: record) {
                        streamURL = url
                        break
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                guard let streamURL else {
                    errorMessage = "磁力元数据获取超时，已加入下载列表，可在下载页边下边播。"
                    return
                }
                result = PlayResult(url: streamURL.absoluteString)
            }
            let resume = resumePosition(forEpisodeTitle: episode.title)
            store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title)
            presentation = PlayerPresentation(
                title: "\(displayItem.title) \(episode.title)",
                result: result,
                episodeTitle: episode.title,
                resumePosition: resume,
                lineIndex: detail?.lines.firstIndex(where: { $0.name == lineName })
                    ?? selectedLineIndex)
        } catch {
            AppLogger.shared.log("DETAIL", "解析播放地址失败 \(episode.title): \(error.localizedDescription)")
            failedEpisode = (episode.title, lineName)
            errorMessage = error.localizedDescription
        }
    }
}
