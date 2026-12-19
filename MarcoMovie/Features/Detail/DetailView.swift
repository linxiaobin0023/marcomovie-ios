import CoreMedia
import AVFoundation
import SwiftUI

/// 详情页：条目信息、线路/剧集列表、收藏；点剧集经引擎解析后 sheet 打开播放器。
/// PlayerView 由播放器层提供，init 签名 PlayerView(title: String, result: PlayResult)。
struct DetailView: View {
    let item: MediaItem
    let source: SourceConfig

    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var detail: MediaDetail? = nil
    @State private var isLoading = false
    @State private var resolvingEpisodeId: String? = nil
    @State private var errorMessage: String? = nil
    @State private var presentation: PlayerPresentation? = nil
    @State private var reversedEpisodes = false
    @State private var episodeGrid = false
    @State private var followReminder = false
    @State private var selectedLineIndex = 0
    /// 解析失败待换线路重试的集（标题 + 失败线路名）。
    @State private var failedEpisode: (title: String, lineName: String)? = nil
    /// TMDB 元数据（用户填了 Key 才查）。
    @State private var tmdb: TMDBMetadata? = nil
    @State private var showAIQA = false
    /// 内嵌小窗播放（详情页沉浸式：先小窗，点全屏进横屏极简控制）。
    @State private var inline: InlinePlayback? = nil
    /// 海报主色（背景取色融合），海报加载后提取、动画过渡。
    @State private var posterDominant: Color? = nil
    /// 主色对应的海报 URL，作动画触发值（不依赖 Color 的 Equatable）。
    @State private var posterDominantKey: String? = nil
    /// 跨小窗与全屏共享的播放器会话（切全屏零重建、不断流）。
    @StateObject private var playerSession = PlayerSession()
    /// 标记正在由小窗移交至全屏（抑制小窗 onDisappear 暂停）。
    @State private var handingOffToFullscreen = false
    /// 秒播预加载缓存：key=线路名|集 id，值带时间戳（直链可能过期，TTL 内才命中）。
    @State private var preloadedResults: [String: (result: PlayResult, at: Date)] = [:]
    /// 进行中的预解析任务（点播放时若正预解析同一集，等它完成而非重复解析）。
    @State private var preloadTasks: [String: Task<Void, Never>] = [:]

    private struct InlinePlayback: Identifiable {
        let id = UUID()
        let episode: PlayEpisode
        let lineName: String
        let result: PlayResult
        let resume: Double
    }

    private struct PlayerPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
        let episodeTitle: String
        let resumePosition: Double
        let lineIndex: Int
        let reusingLoadedPlayback: Bool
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
        .ignoresSafeArea(edges: .top)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // 返回键不走 toolbar：ScrollView ignoresSafeArea(.top) 后 Hero 海报与
        // 渐变层顶到屏幕最上方、压在透明导航栏之下，toolbar 里的玻璃键点击
        // 被沉浸层吞掉（且首页 navigationBarHidden 状态会传染推入页）。
        // 改为整页隐藏导航栏，返回键用 overlay 固定左上、层级最高，独立于
        // 滚动内容，44pt 热区 + contentShape 确保可点。
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .background { posterBackground.ignoresSafeArea() }
        .overlay(alignment: .topLeading) {
            // GeometryReader 的 safeAreaInsets 相对其自身 frame：无论 overlay
            // 是否被 ignoresSafeArea 撑到屏幕顶，返回键都落在安全区下方。
            GeometryReader { geo in
                backButton
                    .padding(.leading, MMDesign.Space.page)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .topLeading)
            }
        }
        .preferredColorScheme(.dark)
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
        .fullScreenCover(item: $presentation, onDismiss: {
            handingOffToFullscreen = false
        }) { presentation in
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
                    try await resolveEpisodeWithPreload(line: line, episode: episode)
                },
                session: playerSession,
                reusingLoadedPlayback: presentation.reusingLoadedPlayback,
                onPreloadNextEpisode: { line, episode in
                    startPreload(episode, lineName: line.name)
                })
        }
        .mmAnimation(MMDesign.Motion.spring, value: selectedLineIndex)
        .mmAnimation(MMDesign.Motion.spring, value: inline == nil)
        .mmAnimation(MMDesign.Motion.fade, value: isLoading)
        .task {
            // 详情页后台静默预热 MPVRuntime.framework，首播时直接命中已映射库（零感知延迟）。
            if store.settings.preferMPVPlayer {
                MPVPlayerEngine.prewarmRuntimeAsync()
            }
            // 详情加载与 TMDB 查询完全并行，互不阻塞。
            async let tmdbFetch = fetchTMDB()
            await loadDetail()
            // 秒播预加载：详情一到就并行预解析「继续/首集」，点播放命中缓存直达小窗。
            preloadContinueOrFirst()
            // 进详情自动小窗续播上次集（无历史不自动播）；play() 复用进行中预解析。
            if inline == nil, let record = historyRecord,
               let target = episode(matchingTitle: record.episodeTitle) {
                await play(target.episode, lineName: target.line.name)
            }
            tmdb = await tmdbFetch
        }
        .onChange(of: selectedLineIndex) { _ in
            // 切线路后预解析新线路首集（已有缓存/进行中则跳过）。
            guard let detail, detail.lines.indices.contains(selectedLineIndex),
                  let first = detail.lines[selectedLineIndex].episodes.first
            else { return }
            startPreload(first, lineName: detail.lines[selectedLineIndex].name)
        }
        .onDisappear {
            // 弹出全屏播放器时不要取消预加载任务或停播，仅真正离开详情页时清理。
            guard presentation == nil && !handingOffToFullscreen else { return }
            preloadTasks.values.forEach { $0.cancel() }
            preloadTasks.removeAll()
            playerSession.pauseAll()
        }
    }

    private func fetchTMDB() async -> TMDBMetadata? {
        guard TMDBService.isEnabled else { return nil }
        return await TMDBService.search(title: displayItem.title,
                                        year: displayItem.year)
    }

    /// 左上玻璃返回键：overlay 最高层，44pt 热区整圆可点。
    private var backButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .mmPlayerGlass(radius: 22)
                .contentShape(Circle())
        }
        .buttonStyle(MMPressStyle(scale: 0.92))
        .accessibilityLabel("返回")
        .zIndex(999)
    }

    /// 背景：海报主色（顶部）→ 黑渐变融合；主色未提取到时纯黑，
    /// 提取完成后动画过渡。Hero 底部渐变收尾到 blendMid 与此衔接无接缝。
    private var posterBackground: some View {
        let dominant = posterDominant ?? .black
        return LinearGradient(
            stops: [
                .init(color: dominant.mmDimmed(0.85), location: 0),
                .init(color: dominant.mmDimmed(0.45), location: 0.42),
                .init(color: .black, location: 0.78),
                .init(color: .black, location: 1),
            ],
            startPoint: .top, endPoint: .bottom)
            .animation(.easeInOut(duration: 0.6), value: posterDominantKey)
    }

    /// Hero 底部收尾色，与背景渐变中段同色，海报下沿融入背景。
    private var heroBlendColor: Color {
        (posterDominant ?? .black).mmDimmed(0.45)
    }

    /// 海报加载后在后台提取主色（降采样 24×24，零主线程阻塞）。
    private func updatePosterDominant(_ image: UIImage, cacheKey: String) {
        guard cacheKey != posterDominantKey else { return }
        Task {
            guard let color = await PosterColorExtractor.dominantColorAsync(for: image, cacheKey: cacheKey)
            else { return }
            withAnimation(.easeInOut(duration: 0.6)) {
                posterDominant = color
                posterDominantKey = cacheKey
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
            // 背景大图沉浸 + 内嵌小窗
            ZStack(alignment: .top) {
                if let urlString = displayItem.posterURL ?? tmdb?.posterURL {
                    PosterView(urlString: urlString, fillFrame: true, cornerRadius: 0,
                               onImageLoaded: { image in
                                   updatePosterDominant(image, cacheKey: urlString)
                               })
                        .frame(height: inline == nil ? 430 : 330)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        // 海报纯展示，不参与点击，避免遮挡左上返回键/小窗控件。
                        .allowsHitTesting(false)
                } else {
                    Color(white: 0.08).frame(height: 330)
                        .allowsHitTesting(false)
                }
                LinearGradient(colors: [.black.opacity(0.45), .clear,
                                        .black.opacity(0.35), heroBlendColor],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: inline == nil ? 430 : 330)
                    .allowsHitTesting(false)
                    .animation(.easeInOut(duration: 0.6), value: posterDominantKey)
                if let inline {
                    InlineMiniPlayer(
                        session: playerSession,
                        avEngine: playerSession.avEngine,
                        mpvEngine: playerSession.mpvEngine,
                        result: inline.result,
                        qualityLabel: qualityLabel(for: inline),
                        resume: inline.resume,
                        isHandingOff: handingOffToFullscreen,
                        onClose: {
                            playerSession.pauseAll()
                            withMMAnimation(MMDesign.Motion.spring) { self.inline = nil }
                        },
                        onFullscreen: { position in
                            // 小窗→全屏无缝移交：保留正在播放的 playerSession 句柄，不暂停不重载，
                            // 全屏 PlayerView 直接挂载同一引擎，零黑屏、零二次缓冲。
                            handingOffToFullscreen = true
                            self.inline = nil
                            presentation = PlayerPresentation(
                                title: "\(displayItem.title) \(inline.episode.title)",
                                result: inline.result,
                                episodeTitle: inline.episode.title,
                                resumePosition: position,
                                lineIndex: detail?.lines.firstIndex(where: { $0.name == inline.lineName }) ?? selectedLineIndex,
                                reusingLoadedPlayback: true)
                        },
                        onProgress: { position, duration in
                            store.updateHistoryProgress(itemId: displayItem.id, sourceId: source.id,
                                                        episodeTitle: inline.episode.title,
                                                        positionSeconds: position, durationSeconds: duration)
                        })
                    .padding(.horizontal, 18)
                    .padding(.top, 128)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .center)).combined(with: .offset(y: 10)))
                }
            }
            .mmAnimation(MMDesign.Motion.rotation, value: inline?.id)

            VStack(alignment: .leading, spacing: 0) {
                // 评分徽章行：豆瓣（查到才显示）+ TMDB（有 Key 才有）。
                HStack(spacing: 8) {
                    DoubanRatingBadge(title: displayItem.title, year: displayItem.year)
                    if let tmdb, tmdb.rating > 0 {
                        HStack(spacing: 5) {
                            Text("TMDB").font(.system(size: 11.5, weight: .bold))
                            Image(systemName: "star.fill").font(.system(size: 11))
                            Text(String(format: "%.1f", tmdb.rating))
                                .font(.system(size: 14, weight: .bold)).monospacedDigit()
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).frame(height: 26)
                        .background(.white.opacity(0.16), in: Capsule())
                    }
                }
                Text(displayItem.title)
                    .font(.system(size: 36, weight: .bold)).tracking(-0.6)
                    .foregroundColor(.white)
                    .padding(.top, 12)
                HStack(spacing: 10) {
                    // 源下拉收进元信息行：切换线路不占版面。
                    if let detail, detail.lines.count > 1,
                       detail.lines.indices.contains(selectedLineIndex) {
                        Menu {
                            ForEach(Array(detail.lines.enumerated()), id: \.offset) { index, line in
                                Button {
                                    withMMAnimation(MMDesign.Motion.snappy) { selectedLineIndex = index }
                                } label: {
                                    if index == selectedLineIndex {
                                        Label(line.name, systemImage: "checkmark")
                                    } else {
                                        Text(line.name)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(detail.lines[selectedLineIndex].name)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11).frame(height: 28)
                            .background(.white.opacity(0.16), in: Capsule())
                        }
                    }
                    if let meta = metaLine {
                        Text(meta)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                .padding(.top, 10)
                HStack(spacing: 12) {
                    Button {
                        if let record = historyRecord,
                           let target = episode(matchingTitle: record.episodeTitle) {
                            Task { await play(target.episode, lineName: target.line.name) }
                        } else if let detail, detail.lines.indices.contains(selectedLineIndex),
                                  let first = detail.lines[selectedLineIndex].episodes.first {
                            Task { await play(first, lineName: detail.lines[selectedLineIndex].name) }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if resolvingEpisodeId != nil { ProgressView().tint(.black) }
                            else { Image(systemName: "play.fill") }
                            Text(historyRecord.map(continueLabel) ?? "播放").lineLimit(1)
                        }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity).frame(height: 54)
                        .background(.white).clipShape(Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                    .disabled(resolvingEpisodeId != nil)
                    glassIcon(isFavorite ? "heart.fill" : "heart", label: "收藏") {
                        store.toggleFavorite(item: displayItem, source: source)
                    }
                }
                .padding(.top, 22)
                // 小圆钮组：换源 / 下载 / 追更（+ AI 问答）
                HStack(spacing: 10) {
                    smallAction("arrow.triangle.2.circlepath", "换源") {
                        guard let detail, detail.lines.count > 1 else { return }
                        withMMAnimation(MMDesign.Motion.snappy) { selectedLineIndex = (selectedLineIndex + 1) % detail.lines.count }
                    }
                    smallAction("arrow.down.circle", "下载") {
                        if let episode = currentEpisode() {
                            Task { await download(episode) }
                        }
                    }
                    smallAction(followReminder ? "bell.fill" : "bell",
                                followReminder ? "已追更" : "追更") {
                        followReminder.toggle()
                        UserDefaults.standard.set(followReminder, forKey: followKey)
                    }
                    if AIService.isEnabled {
                        smallAction("sparkles", "AI问答") { showAIQA = true }
                    }
                    Spacer()
                }
                .padding(.top, 12)
                .onAppear {
                    followReminder = UserDefaults.standard.bool(forKey: followKey)
                }
                if let description = displayItem.description ?? tmdb?.overview,
                   !description.isEmpty {
                    Text(description)
                        .font(.system(size: 14.5)).lineSpacing(5)
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(4)
                        .padding(.top, 20)
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, inline == nil ? -70 : 6)
        }
    }

    private func glassIcon(_ icon: String, label: String = "", action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundColor(.white)
                .frame(width: 54, height: 54)
                .mmPlayerGlass(radius: 27)
        }
        .buttonStyle(MMPressStyle(scale: 0.92))
        .accessibilityLabel(label)
    }

    private var followKey: String { "mm.follow.\(source.id.uuidString).\(item.id)" }

    private func smallAction(_ icon: String, _ title: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14).frame(height: 40)
            .mmPlayerGlass(radius: 20)
            .contentShape(Capsule())
        }
        .buttonStyle(MMPressStyle(scale: 0.95))
        .accessibilityLabel(title)
    }

    /// 当前集：小窗在播 > 历史集 > 当前线路首集（下载按钮用）。
    private func currentEpisode() -> PlayEpisode? {
        if let inline { return inline.episode }
        if let record = historyRecord,
           let target = episode(matchingTitle: record.episodeTitle) {
            return target.episode
        }
        guard let detail, detail.lines.indices.contains(selectedLineIndex)
        else { return nil }
        return detail.lines[selectedLineIndex].episodes.first
    }

    private func qualityLabel(for inline: InlinePlayback) -> String {
        let name = inline.lineName.uppercased()
        if name.contains("4K") { return "4K" }
        if name.contains("1080") { return "1080p" }
        if name.contains("720") { return "720p" }
        return (inline.result.format ?? "HD").uppercased()
    }

    /// 清晰度分级：4K 金 / 1080 蓝灰 / 720 灰 / 其他绿点。
    private static func tierColor(_ name: String) -> Color {
        let upper = name.uppercased()
        if upper.contains("4K") || upper.contains("2160") || upper.contains("蓝光") {
            return Color(red: 0.85, green: 0.68, blue: 0.25)
        }
        if upper.contains("1080") { return Color(red: 0.45, green: 0.62, blue: 0.85) }
        if upper.contains("720") { return Color.white.opacity(0.55) }
        return MMDesign.success
    }

    /// 推荐线路：清晰度最高者（4K > 1080 > 720 > 首条）。
    private static func recommendedLineIndex(_ lines: [PlayLine]) -> Int {
        func score(_ name: String) -> Int {
            let upper = name.uppercased()
            if upper.contains("4K") || upper.contains("2160") || upper.contains("蓝光") { return 4 }
            if upper.contains("1080") { return 3 }
            if upper.contains("720") { return 2 }
            if upper.contains("高清") || upper.contains("HD") { return 1 }
            return 0
        }
        return lines.indices.max(by: { score(lines[$0].name) < score(lines[$1].name) }) ?? 0
    }

    private func linesPicker(_ detail: MediaDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("清晰度 / 线路").font(.system(size: 17, weight: .semibold)).foregroundColor(.white).padding(.horizontal, MMDesign.Space.page)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(detail.lines.enumerated()), id: \.offset) { index, line in
                        Button {
                            withMMAnimation(MMDesign.Motion.snappy) { selectedLineIndex = index }
                        } label: {
                            HStack(spacing: 7) {
                                if selectedLineIndex != index {
                                    Circle().fill(Self.tierColor(line.name))
                                        .frame(width: 6, height: 6)
                                }
                                Text(line.name)
                                    .font(.system(size: 13, weight: .semibold))
                                if index == Self.recommendedLineIndex(detail.lines) {
                                    Text("推荐")
                                        .font(.system(size: 10.5, weight: .heavy))
                                        .foregroundColor(selectedLineIndex == index
                                                         ? .white : .black)
                                        .padding(.horizontal, 6).frame(height: 18)
                                        .background(selectedLineIndex == index
                                                    ? Color.black : Self.tierColor(line.name),
                                                    in: Capsule())
                                }
                            }
                            .foregroundColor(selectedLineIndex == index
                                             ? .black : .white.opacity(0.8))
                            .frame(height: 38)
                            .padding(.horizontal, 16)
                            .background(selectedLineIndex == index ? Color.white : Color.white.opacity(0.12))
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
            content
        }
    }

    // MARK: - TMDB 元数据

    private func tmdbSection(_ tmdb: TMDBMetadata) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(spacing: Theme.spacingS) {
                Text("TMDB")
                    .font(Theme.captionFont.weight(.bold))
                    .foregroundColor(.white)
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
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("剧集 · \(line.episodes.count)")
                    .font(.system(size: 17, weight: .semibold)).foregroundColor(.white)
                Spacer()
                if line.episodes.count > 1 {
                    Button {
                        episodeGrid.toggle()
                    } label: {
                        Image(systemName: episodeGrid ? "list.bullet" : "square.grid.2x2")
                            .font(.system(size: 13, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 34, height: 34).mmPlayerGlass(radius: 17)
                    }
                    .accessibilityLabel(episodeGrid ? "横滑列表" : "网格视图")
                    Button {
                        reversedEpisodes.toggle()
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 13, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 34, height: 34).mmPlayerGlass(radius: 17)
                    }
                    .accessibilityLabel(reversedEpisodes ? "正序" : "倒序")
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            if episodeGrid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 10)],
                          spacing: 10) {
                    ForEach(Array((reversedEpisodes ? Array(line.episodes.reversed()) : line.episodes).enumerated()),
                            id: \.element.id) { index, episode in
                        Button {
                            Task { await play(episode, lineName: line.name) }
                        } label: {
                            VStack(spacing: 3) {
                                Text("\(index + 1)")
                                    .font(.system(size: 16, weight: .bold).monospacedDigit())
                                Text(episode.title)
                                    .font(.system(size: 10.5)).lineLimit(1)
                            }
                            .foregroundColor(inline?.episode.id == episode.id ? .black : .white.opacity(0.9))
                            .frame(maxWidth: .infinity).frame(height: 56)
                            .background(inline?.episode.id == episode.id
                                        ? Color.white : Color.white.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(MMPressStyle(scale: 0.96))
                        .disabled(resolvingEpisodeId != nil)
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            } else {
                ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: 10) {
                        if let currentId = inline?.episode.id
                            ?? line.episodes.first(where: { isLastWatched($0) })?.id {
                            Button {
                                withMMAnimation(MMDesign.Motion.spring) {
                                    proxy.scrollTo(currentId, anchor: .center)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "scope")
                                    Text("定位当前集")
                                }
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.white.opacity(0.85))
                                .padding(.horizontal, 12).frame(height: 30)
                                .mmPlayerGlass(radius: 15)
                            }
                            .padding(.horizontal, MMDesign.Space.page)
                        }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(Array((reversedEpisodes ? Array(line.episodes.reversed()) : line.episodes).enumerated()),
                            id: \.element.id) { index, episode in
                        Button {
                            Task { await play(episode, lineName: line.name) }
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                ZStack(alignment: .bottomLeading) {
                                    PosterView(urlString: displayItem.posterURL ?? tmdb?.posterURL,
                                               fillFrame: true)
                                        .frame(width: 108, height: 162)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                    LinearGradient(colors: [.clear, .black.opacity(0.75)],
                                                   startPoint: .center, endPoint: .bottom)
                                        .frame(width: 108, height: 162)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                    HStack {
                                        Text("\(index + 1)")
                                            .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                                        Spacer()
                                        if resolvingEpisodeId == episode.id {
                                            ProgressView().tint(.white).scaleEffect(0.75)
                                        } else if inline?.episode.id == episode.id {
                                            Image(systemName: "speaker.wave.2.fill")
                                                .font(.system(size: 11)).foregroundColor(.white)
                                        }
                                    }
                                    .padding(8)
                                    if isLastWatched(episode), let record = historyRecord,
                                       record.durationSeconds > 0 {
                                        GeometryReader { geo in
                                            Capsule().fill(.white)
                                                .frame(width: geo.size.width * min(record.positionSeconds / record.durationSeconds, 1),
                                                       height: 3)
                                                .frame(maxHeight: .infinity, alignment: .bottom)
                                        }
                                        .frame(width: 108, height: 162)
                                    }
                                }
                                .overlay(RoundedRectangle(cornerRadius: 12)
                                    .stroke(inline?.episode.id == episode.id ? Color.white : Color.white.opacity(0.14),
                                            lineWidth: inline?.episode.id == episode.id ? 1.6 : 0.6))
                                Text(episode.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.white.opacity(0.9)).lineLimit(1)
                                Text(String(format: "%02d", index + 1))
                                    .font(.system(size: 11.5)).monospacedDigit()
                                    .foregroundColor(.white.opacity(0.45))
                            }
                            .frame(width: 108, alignment: .leading)
                        }
                        .buttonStyle(MMPressStyle(scale: 0.98))
                        .disabled(resolvingEpisodeId != nil)
                        .id(episode.id)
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

                    }
                }
            }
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
        let cacheKey = "\(source.id.uuidString)::\(item.id)"
        var showedCache = false
        switch LocalCache.shared.lookup(namespace: "detail", key: cacheKey, as: MediaDetail.self) {
        case .fresh(let cached):
            detail = cached
            AppLogger.shared.log("DETAIL", "\(item.title) 命中详情缓存: 线路 \(cached.lines.count)")
            return
        case .stale(let cached):
            detail = cached
            showedCache = true
        case .miss:
            break
        }
        isLoading = !showedCache
        defer { isLoading = false }
        let start = Date()
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let fetched = try await engine.detail(config: source, itemId: item.id)
            detail = fetched
            LocalCache.shared.store(fetched, namespace: "detail", key: cacheKey,
                                    ttl: 300, staleTTL: 86_400)
            SourceHealthTracker.shared.record(
                sourceId: source.id,
                elapsedMs: Date().timeIntervalSince(start) * 1000,
                succeeded: true)
            AppLogger.shared.log("DETAIL", "\(item.title) 详情加载完成: 线路 \(fetched.lines.count)")
        } catch {
            SourceHealthTracker.shared.record(
                sourceId: source.id,
                elapsedMs: Date().timeIntervalSince(start) * 1000,
                succeeded: false)
            AppLogger.shared.log("DETAIL", "\(item.title) 详情加载失败: \(error.localizedDescription)")
            if !showedCache {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 播放器内选集/连播解析：优先命中 DetailView 的预加载缓存或等待在途预解析，
    /// 命中后顺手预解析下一集，实现连播 0 等待。
    private func resolveEpisodeWithPreload(line: PlayLine, episode: PlayEpisode) async throws -> PlayResult {
        let key = preloadKey(episode, lineName: line.name)
        var resolved: PlayResult?
        if let cached = validPreloaded(key) {
            AppLogger.shared.log("DETAIL", "播放器内切换命中预加载: \(line.name) \(episode.title)")
            resolved = cached
        } else if let task = preloadTasks[key] {
            await task.value
            resolved = validPreloaded(key)
        }
        let finalResult: PlayResult
        if let resolved {
            finalResult = resolved
        } else {
            let engine = EngineRegistry.shared.engine(for: source)
            let fresh = try await engine.play(config: source, episode: episode)
            preloadedResults[key] = (fresh, Date())
            finalResult = fresh
        }
        store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title)
        AppLogger.shared.log("DETAIL", "播放器内切换 \(line.name) \(episode.title)")
        if let idx = line.episodes.firstIndex(where: { $0.id == episode.id }),
           idx + 1 < line.episodes.count {
            startPreload(line.episodes[idx + 1], lineName: line.name)
        }
        return finalResult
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

    // MARK: - 秒播预加载

    /// 预加载缓存有效期：签名直链可能过期，超期视为未命中重新解析。
    private static let preloadTTL: TimeInterval = 300

    private func preloadKey(_ episode: PlayEpisode, lineName: String) -> String {
        "\(lineName)|\(episode.id)"
    }

    private func validPreloaded(_ key: String) -> PlayResult? {
        guard let entry = preloadedResults[key],
              Date().timeIntervalSince(entry.at) < Self.preloadTTL else { return nil }
        return entry.result
    }

    /// 详情加载后预解析目标：有历史续播集优先，否则当前线路首集
    /// （与头部播放按钮的默认目标一致）。
    private func preloadContinueOrFirst() {
        if let record = historyRecord,
           let target = episode(matchingTitle: record.episodeTitle) {
            startPreload(target.episode, lineName: target.line.name)
        } else if let detail, detail.lines.indices.contains(selectedLineIndex),
                  let first = detail.lines[selectedLineIndex].episodes.first {
            startPreload(first, lineName: detail.lines[selectedLineIndex].name)
        }
    }

    /// 后台预解析一集并缓存结果 + 轻量预热 AVAsset（不再发阻塞 5s 的 HEAD preconnect）。
    private func startPreload(_ episode: PlayEpisode, lineName: String) {
        let key = preloadKey(episode, lineName: lineName)
        guard validPreloaded(key) == nil, preloadTasks[key] == nil else { return }
        let source = self.source
        preloadTasks[key] = Task {
            defer { self.preloadTasks[key] = nil }
            do {
                let engine = EngineRegistry.shared.engine(for: source)
                let result = try await engine.play(config: source, episode: episode)
                guard !Task.isCancelled else { return }
                self.preloadedResults[key] = (result, Date())
                AppLogger.shared.log("DETAIL", "预解析完成: \(episode.title) -> \(result.url)")
                if PlayerEngineSelection.preferredKind(for: result) == .avPlayer {
                    AVPlayerEngine.prewarm(result: result)
                }
            } catch {
                if !Task.isCancelled {
                    AppLogger.shared.log("DETAIL", "预解析失败(静默): \(episode.title) \(error.localizedDescription)")
                }
            }
        }
    }

    private func play(_ episode: PlayEpisode, lineName: String) async {
        let key = preloadKey(episode, lineName: lineName)
        // 秒播命中：预解析结果直接进小窗，不转圈、不等引擎。
        if let cached = validPreloaded(key) {
            AppLogger.shared.log("DETAIL", "秒播命中预加载: \(episode.title)")
            await present(cached, episode: episode, lineName: lineName)
            return
        }
        resolvingEpisodeId = episode.id
        defer { resolvingEpisodeId = nil }
        // 同一集正在预解析：等它完成复用结果，不重复打引擎。
        if let task = preloadTasks[key] {
            await task.value
            if let cached = validPreloaded(key) {
                await present(cached, episode: episode, lineName: lineName)
                return
            }
        }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.play(config: source, episode: episode)
            preloadedResults[key] = (result, Date())
            AppLogger.shared.log("DETAIL", "解析播放地址成功: \(displayItem.title) \(episode.title) -> \(result.url)")
            await present(result, episode: episode, lineName: lineName)
        } catch {
            AppLogger.shared.log("DETAIL", "解析播放地址失败 \(episode.title): \(error.localizedDescription)")
            failedEpisode = (episode.title, lineName)
            errorMessage = error.localizedDescription
        }
    }

    /// 解析结果进小窗（磁力先入 BT 队列等边下边播直链）。
    private func present(_ rawResult: PlayResult, episode: PlayEpisode,
                         lineName: String) async {
        var result = rawResult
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
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
            }
            guard let streamURL else {
                errorMessage = "磁力元数据获取超时，已加入下载列表，可在下载页边下边播。"
                return
            }
            result = PlayResult(url: streamURL.absoluteString)
        }
        let resume = resumePosition(forEpisodeTitle: episode.title)
        store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title)
        // 先内嵌小窗播放，点全屏再进横屏极简控制（视频同款）。
        withMMAnimation(MMDesign.Motion.rotation) {
            inline = InlinePlayback(episode: episode, lineName: lineName,
                                    result: result, resume: resume)
        }
        // 顺带预解析下一集，连播/点下一集同样秒开。
        if let detail,
           let line = detail.lines.first(where: { $0.name == lineName }),
           let idx = line.episodes.firstIndex(where: { $0.id == episode.id }),
           idx + 1 < line.episodes.count {
            startPreload(line.episodes[idx + 1], lineName: lineName)
        }
    }
}

// MARK: - 内嵌小窗播放器

/// 详情页小窗：画质徽章、关闭、进度、暂停、全屏。
/// 共享 `PlayerSession` 双引擎（AVPlayer + mpv 皆可小窗直播，切全屏无缝接管不重载）。
private struct InlineMiniPlayer: View {
    let session: PlayerSession
    @ObservedObject var avEngine: AVPlayerEngine
    @ObservedObject var mpvEngine: MPVPlayerEngine
    let result: PlayResult
    let qualityLabel: String
    let resume: Double
    let isHandingOff: Bool
    let onClose: () -> Void
    let onFullscreen: (Double) -> Void
    let onProgress: (Double, Double) -> Void

    @State private var lastReported: Double = -10
    @State private var techBadges: [String] = []
    @State private var activeKind: PlayerEngineKind = .avPlayer

    private var isPlaying: Bool { activeKind == .avPlayer ? avEngine.isPlaying : mpvEngine.isPlaying }
    private var isBuffering: Bool { activeKind == .avPlayer ? avEngine.isBuffering : mpvEngine.isBuffering }
    private var currentTime: Double { activeKind == .avPlayer ? avEngine.currentTime : mpvEngine.currentTime }
    private var duration: Double { activeKind == .avPlayer ? avEngine.duration : mpvEngine.duration }

    var body: some View {
        ZStack {
            Color.black
            if activeKind == .avPlayer {
                InlinePlayerLayer(player: avEngine.player)
            } else {
                MPVRenderView(engine: mpvEngine)
            }
            VStack {
                HStack(spacing: 8) {
                    Text(qualityLabel)
                        .font(.system(size: 11, weight: .heavy)).foregroundColor(.black)
                        .padding(.horizontal, 7).frame(height: 20)
                        .background(.white, in: RoundedRectangle(cornerRadius: 5))
                    if let format = result.format, !format.isEmpty {
                        Text(format.uppercased())
                            .font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                    }
                    ForEach(techBadges, id: \.self) { badge in
                        Text(badge)
                            .font(.system(size: 10.5, weight: .bold)).foregroundColor(.white.opacity(0.9))
                            .padding(.horizontal, 6).frame(height: 18)
                            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                    }
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                            .frame(width: 30, height: 30).mmPlayerGlass(radius: 15)
                    }
                    .accessibilityLabel("关闭小窗")
                }
                Spacer()
                if isBuffering {
                    ProgressView().tint(.white)
                    Spacer()
                }
                HStack(spacing: 12) {
                    Button {
                        if activeKind == .avPlayer {
                            avEngine.isPlaying ? avEngine.pause() : avEngine.play()
                        } else {
                            mpvEngine.isPlaying ? mpvEngine.pause() : mpvEngine.play()
                        }
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                            .frame(width: 34, height: 34).contentShape(Circle())
                    }
                    .accessibilityLabel(isPlaying ? "暂停" : "播放")
                    Text(PlayerView.formatTime(currentTime))
                        .font(.system(size: 12).monospacedDigit()).foregroundColor(.white)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.3))
                            Capsule().fill(.white)
                                .frame(width: geo.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                    Text(PlayerView.formatTime(duration))
                        .font(.system(size: 12).monospacedDigit()).foregroundColor(.white.opacity(0.85))
                    Button { onFullscreen(currentTime) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                            .frame(width: 34, height: 34).contentShape(Circle())
                    }
                    .accessibilityLabel("全屏播放")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.65)],
                                           startPoint: .top, endPoint: .bottom))
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.18), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.5), radius: 24, y: 10)
        .onAppear {
            let preferred = PlayerEngineSelection.preferredKind(for: result)
            activeKind = preferred
            session.activeURL = result.url
            session.activeKind = preferred
            if preferred == .avPlayer {
                mpvEngine.pause()
                avEngine.load(result: result, startAt: resume)
                avEngine.play()
                Task { await loadTechBadges() }
            } else {
                avEngine.pause()
                mpvEngine.load(result: result, startAt: resume)
                mpvEngine.play()
            }
        }
        .onDisappear {
            // 移交全屏时不断流；普通收起小窗才暂停。
            guard !isHandingOff else { return }
            session.pauseAll()
        }
        .onChange(of: currentTime) { time in
            if abs(time - lastReported) >= 5 {
                lastReported = time
                onProgress(time, duration)
            }
        }
    }

    private var progress: Double {
        duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
    }

    /// 小窗技术徽章：帧率 + 音频编码（AVAsset 轨道信息，取不到不显示）。
    private func loadTechBadges() async {
        guard let asset = avEngine.player.currentItem?.asset else { return }
        var badges: [String] = []
        if let video = try? await asset.loadTracks(withMediaType: .video).first,
           let rate = try? await video.load(.nominalFrameRate), rate > 0 {
            badges.append("\(Int(rate.rounded()))fps")
        }
        if let audio = try? await asset.loadTracks(withMediaType: .audio).first,
           let descriptions = try? await audio.load(.formatDescriptions),
           let description = descriptions.first {
            let subtype = CMFormatDescriptionGetMediaSubType(description)
            let codec = String(bytes: [UInt8((subtype >> 24) & 0xff),
                                        UInt8((subtype >> 16) & 0xff),
                                        UInt8((subtype >> 8) & 0xff),
                                        UInt8(subtype & 0xff)], encoding: .ascii)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            let name = ["mp4a": "AAC", "ac-3": "AC3", "ec-3": "EAC3",
                        "Opus": "Opus", "flac": "FLAC"][codec] ?? codec.uppercased()
            if !name.isEmpty { badges.append(name) }
        }
        techBadges = badges
    }
}

private struct InlinePlayerLayer: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspectFill
        view.backgroundColor = .black
        return view
    }
    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
