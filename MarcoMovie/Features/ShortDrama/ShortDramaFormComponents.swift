import SwiftUI

// MARK: - 短剧形态区分（线 A，2026-12-23 用户要求）
//
// 用户原话两段合起来读：「区分好短剧和影视剧的区别」+ 纠正
// 「不是去掉海报选片的入口，是要增加海报选片的入口」+「参考
// 红果短剧的做法」。落点：
// - 资源隔离（2026-12-23 定版线 B，用户确认口径）：首页=剧集
//   模式、第二 Tab=短剧模式，接口资源不混——首页召回排除短剧
//   分类整架与短剧形态条目（ShortDramaIsolationPolicy），短剧
//   Tab 只召回短剧插件源 + 普通源短剧分类/专题并负向过滤影视
//   条目；搜索/收藏/历史是跨模式面，保留条目但打「短剧」徽标
//   明示形态，点按进短剧形态（ShortDramaModeCover 单条 Feed）
//   而非影视详情，不串扰。
// - 短剧自己的海报选片走独立剧场页 ShortDramaPosterBrowseView
//   （分类频道/热门分区/海报网格/追剧），点海报进 Feed 剧集模式，
//   不进影视详情页；
// - Feed 内「详情」入口换 ShortDramaInfoSheet（剧名/简介/集数/
//   选集/追剧，无海报选片网格），供线 B/主线替换现有
//   fullScreenCover DetailView 入口。只借鉴红果的信息架构与
//   交互（剧场选片、集数角标、追剧、选集已看标记），不复制
//   其素材/文案/代码；视觉仍 D4 黑白灰玻璃。

/// 短剧形态判定（纯逻辑，单测覆盖）。复用数据层分类器打分，
/// 本层只决定「影视流里要不要打短剧徽标」，阈值比 Feed 供给
/// 更保守：宁可漏标，不把长剧误标成短剧。
enum ShortDramaFormPolicy {

    /// - categoryName：条目当前所在分类（首页选中分类时传，
    ///   推荐流/搜索传 nil）。分类名命中短剧关键词即明示——
    ///   用户正站在短剧货架前，整架条目都是短剧形态。
    /// - sourceKind：专用短剧插件源（hgPlugin）放宽到 candidate
    ///   档：插件源供给本身就是短剧货架，typeName 中信号+集数
    ///   这类 candidate 在普通源不标、在插件源标。
    /// - 普通源只标 confirmed：集数多/标题带「短剧」这类弱信号
    ///   单独到不了 confirmed，长剧（40+ 集完结）不会误标。
    static func shouldBadge(item: MediaItem,
                            sourceKind: SourceKind?,
                            categoryName: String? = nil) -> Bool {
        if let categoryName, ShortDramaClassifier.isShortCategory(categoryName) {
            return true
        }
        let classification = ShortDramaClassifier.classify(
            item: item, categoryName: categoryName)
        switch classification.tier {
        case .confirmed:
            return true
        case .candidate:
            return sourceKind == .hgPlugin
        case .rejected:
            return false
        }
    }

    /// 集数角标文案（红果式海报角标：总集数/更新进度一眼可见）。
    /// 数据口径如实：remarks 写「更新至12集」就报更新至，
    /// 写「全80集」报全集，只有总数时报「共N集」；
    /// 都没有返回 nil 不编造（列表阶段集数本就可能未知）。
    static func episodeBadgeText(totalEpisodes: Int?,
                                 remarks: String?) -> String? {
        if let remarks {
            let trimmed = remarks.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("更新至"),
               let count = ShortDramaClassifier.episodeCount(fromRemarks: trimmed) {
                return "更新至\(count)集"
            }
            if ShortDramaClassifier.isFinished(remarks: trimmed),
               let count = ShortDramaClassifier.episodeCount(fromRemarks: trimmed) {
                return "全\(count)集"
            }
        }
        if let totalEpisodes, totalEpisodes > 0 {
            return "共\(totalEpisodes)集"
        }
        if let remarks {
            let trimmed = remarks.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("集"), trimmed.count <= 10 {
                return trimmed
            }
        }
        return nil
    }

    /// 已看进度文案（红果式「看到第X集」）：从历史集名解析集号，
    /// 解析不出返回 nil。集名形态「第12集」「12」「EP12」都认，
    /// 只取第一个整数且须在合理集数范围内，防把年份当集号。
    static func watchedEpisodeIndex(episodeTitle: String?) -> Int? {
        guard let episodeTitle else { return nil }
        // 「第12集」优先认「第」后集号，避免 S01E12/季号抢先。
        let text: Substring
        if let marker = episodeTitle.firstIndex(of: "第") {
            text = episodeTitle[episodeTitle.index(after: marker)...]
        } else {
            text = episodeTitle[...]
        }
        var digits = ""
        for ch in text {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        guard let value = Int(digits), (1...2000).contains(value) else { return nil }
        return value - 1 // 转 0 基下标，与 Feed episodeIndex 同口径
    }

    static func watchedText(episodeTitle: String?,
                            totalEpisodes: Int?) -> String? {
        guard let index = watchedEpisodeIndex(episodeTitle: episodeTitle) else {
            return nil
        }
        if let totalEpisodes, totalEpisodes > 0 {
            return "看到第\(index + 1)集 / 共\(totalEpisodes)集"
        }
        return "看到第\(index + 1)集"
    }
}

/// 资源隔离判定（纯逻辑，单测 ShortDramaIsolationTests 覆盖）。
///
/// 三个面共用同一形态判定，避免「徽标说是短剧、点开进影视
/// 详情」或「首页藏了、短剧 Tab 又召回影视」的串扰：
/// - 首页（剧集模式）：短剧形态条目、短剧分类整架与短剧观看
///   历史一律不展示（历史数据本身不删）；
/// - 短剧 Tab（短剧模式）：只收短剧形态，影视条目负向过滤；
/// - 搜索/收藏/历史总页（跨模式）：不排除，徽标 + 按形态分流点按。
///
/// 形态判定复用 ShortDramaFormPolicy（整架分类 / confirmed /
/// 插件源 candidate），另加一条：专用短剧插件源（sourceTier 0，
/// 名称含短剧/黄果/红果的插件源）整源即短剧货架，其条目哪怕
/// 单条信号弱（rejected 档）也按短剧形态处理——首页整源排除、
/// 跨模式面整源打徽标进短剧形态。普通源 candidate（信号不足
/// 以定性）不算短剧形态，留在首页防误杀影视剧。
enum ShortDramaIsolationPolicy {

    /// 点按分流形态：影视详情 vs 短剧形态。
    enum OpenForm: Equatable {
        case series
        case shortDrama
    }

    /// 专用短剧插件源：整源短剧货架（与 Feed 供给优先级同口径）。
    static func isDedicatedShortDramaSource(_ source: SourceConfig?) -> Bool {
        guard let source else { return false }
        return ShortDramaFeedLogic.sourceTier(source) == 0
    }

    /// 条目是否短剧形态（徽标、首页排除、点按分流共用此判定）。
    static func isShortDramaForm(item: MediaItem,
                                 source: SourceConfig?,
                                 categoryName: String? = nil) -> Bool {
        if isDedicatedShortDramaSource(source) { return true }
        return ShortDramaFormPolicy.shouldBadge(
            item: item, sourceKind: source?.kind, categoryName: categoryName)
    }

    static func openForm(item: MediaItem,
                         source: SourceConfig?,
                         categoryName: String? = nil) -> OpenForm {
        isShortDramaForm(item: item, source: source,
                         categoryName: categoryName)
            ? .shortDrama : .series
    }

    // MARK: 首页隔离（剧集模式不混短剧资源）

    /// 首页分类栏：短剧分类整架不出现；专用短剧源整源不进首页，
    /// 分类栏为空（条目同样整源排除，空态文案明示去短剧 Tab）。
    static func homeCategories(_ categories: [MediaCategory],
                               source: SourceConfig?) -> [MediaCategory] {
        if isDedicatedShortDramaSource(source) { return [] }
        return categories.filter {
            !ShortDramaClassifier.isShortCategory($0.name)
        }
    }

    /// 首页条目过滤（推荐/Hero/分类/上拉续页共用）：排除短剧
    /// 形态条目。categoryName 为条目所在分类（推荐流传 nil，
    /// 此时只能靠条目自身信号定性，普通源 candidate 保留防误杀）。
    static func homeItems(_ items: [MediaItem],
                          source: SourceConfig?,
                          categoryName: String? = nil) -> [MediaItem] {
        items.filter {
            !isShortDramaForm(item: $0, source: source,
                              categoryName: categoryName)
        }
    }

    /// 首页「历史观看/接着看」展示过滤（2026-12-23 用户决定：
    /// 主页历史不要展示短剧观看历史）。只过滤主页展示，不删
    /// 历史数据——短剧 Tab 追剧与收藏/历史总页仍可见。判定与
    /// 首页条目排除共用 isShortDramaForm，不另写一套；全是短剧
    /// 时返回空，首页整区隐藏不留空壳。
    static func homeHistoryEntries(
        _ entries: [(record: HistoryRecord, source: SourceConfig)]
    ) -> [(record: HistoryRecord, source: SourceConfig)] {
        entries.filter {
            !isShortDramaForm(item: $0.record.item, source: $0.source)
        }
    }

    // MARK: 短剧 Tab 隔离（短剧模式不混影视剧）

    /// 负向形态：typeName 明示电影/电视剧/综艺/纪录片/动漫/直播
    /// 且自身不含短剧关键词。分类/专题货架再强也否决——短剧
    /// 分类里塞的电视剧条目、搜索兜底搜到的电影都不进 Feed。
    /// typeName 同时含短剧词（如「短剧·电视剧」）不否决，交打分。
    static func hasNegativeForm(item: MediaItem) -> Bool {
        guard let typeName = item.typeName, !typeName.isEmpty,
              ShortDramaClassifier.keywordLevel(typeName) == nil
        else { return false }
        return ShortDramaClassifier.negativeCategoryKeywords
            .contains { typeName.contains($0) }
    }

    /// 短剧 Feed 召回准入（聚合器 consider 与快照卡过滤共用）：
    /// - 负向形态一律否决（confirmed 也不例外）；
    /// - confirmed 准入（分类/专题/type 强信号定性）；
    /// - candidate 收紧：须有货架证据（分类/专题/typeName 信号）
    ///   或专用短剧源整源背书，或搜索兜底 + 集数证据（连载形态）；
    ///   仅标题关键词+集数、仅搜索命中无集数等弱证据 candidate
    ///   不进 Feed（多为影视剧蹭词），宁缺毋滥防混入。
    /// - rejected 不准入。
    static func acceptsForShortDramaFeed(
        item: MediaItem,
        classification: ShortDramaClassification,
        source: SourceConfig?) -> Bool {
        if hasNegativeForm(item: item) { return false }
        switch classification.tier {
        case .confirmed:
            return true
        case .rejected:
            return false
        case .candidate:
            if isDedicatedShortDramaSource(source) { return true }
            var hasShelfSignal = false
            var hasSearchSignal = false
            var hasEpisodeSignal = false
            for signal in classification.signals {
                switch signal {
                case .category, .topic, .typeName:
                    hasShelfSignal = true
                case .searchKeyword:
                    hasSearchSignal = true
                case .episodeCount:
                    hasEpisodeSignal = true
                case .titleKeyword, .finished, .portraitPoster:
                    break
                }
            }
            return hasShelfSignal || (hasSearchSignal && hasEpisodeSignal)
        }
    }

    /// 快照卡准入（旧版本快照可能含收紧前召回的影视条目，
    /// 秒开上屏前按同一规则复核；卡信号为代表入口信号）。
    static func acceptsFeedCard(item: MediaItem,
                                score: Int,
                                signals: [ShortDramaSignal],
                                source: SourceConfig?) -> Bool {
        acceptsForShortDramaFeed(
            item: item,
            classification: ShortDramaClassification(
                score: score, signals: signals,
                episodeCount: nil, isFinished: false),
            source: source)
    }
}

/// 「短剧」形态徽标：墨底白字小胶囊，压海报左上角。
/// D4 纪律：不用红果式彩色角标，黑白本身即强调。
struct ShortDramaBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "play.rectangle.fill")
                .font(MMDesign.Typography.scaled(size: 9, weight: .semibold,
                                                 relativeTo: .caption2))
            Text("短剧")
                .font(MMDesign.Typography.badge)
        }
        .foregroundColor(MMDesign.onInk)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(MMDesign.ink, in: Capsule())
        .mmDecorative()
    }
}

// MARK: - 短剧信息页（替代 Feed 内影视详情入口）

/// 短剧信息 sheet：剧名/简介/集数/选集/追剧，无海报选片网格。
///
/// 接线（线 B/主线）：Feed 右侧「详情」按钮改呈现本组件，
/// onPlay 关 sheet 回 Feed 续播当前集，onSelectEpisode 关 sheet
/// 并让 Feed 跳到该集（episodeIndex 为 0 基）；episodes 传
/// provider.episodes(for:) 的集表标题即可，未传时选集区只给
/// 「选集播放」入口回 Feed 右抽屉选集，不假装有集表。
/// watchedThroughIndex（0 基）之前的集打已看勾（红果选集口径），
/// 数据来自历史集名 ShortDramaFormPolicy.watchedEpisodeIndex。
struct ShortDramaInfoSheet: View {
    let item: MediaItem
    let source: SourceConfig
    var totalEpisodes: Int? = nil
    var episodes: [PlayEpisode] = []
    var currentEpisodeIndex: Int = 0
    var watchedThroughIndex: Int? = nil
    let isFavorite: Bool
    let onPlay: () -> Void
    var onSelectEpisode: ((Int) -> Void)? = nil
    /// 返回切换后的追剧状态。
    let onToggleFavorite: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var favorite: Bool

    init(item: MediaItem,
         source: SourceConfig,
         totalEpisodes: Int? = nil,
         episodes: [PlayEpisode] = [],
         currentEpisodeIndex: Int = 0,
         watchedThroughIndex: Int? = nil,
         isFavorite: Bool,
         onPlay: @escaping () -> Void,
         onSelectEpisode: ((Int) -> Void)? = nil,
         onToggleFavorite: @escaping () -> Bool) {
        self.item = item
        self.source = source
        self.totalEpisodes = totalEpisodes
        self.episodes = episodes
        self.currentEpisodeIndex = currentEpisodeIndex
        self.watchedThroughIndex = watchedThroughIndex
        self.isFavorite = isFavorite
        self.onPlay = onPlay
        self.onSelectEpisode = onSelectEpisode
        self.onToggleFavorite = onToggleFavorite
        _favorite = State(initialValue: isFavorite)
    }

    /// Feed 项便捷 init（线 B 替换详情入口时直接用）。
    init(feedItem: ShortDramaFeedItem,
         episodes: [PlayEpisode] = [],
         watchedThroughIndex: Int? = nil,
         isFavorite: Bool,
         onPlay: @escaping () -> Void,
         onSelectEpisode: ((Int) -> Void)? = nil,
         onToggleFavorite: @escaping () -> Bool) {
        self.init(item: feedItem.item,
                  source: feedItem.source,
                  totalEpisodes: feedItem.totalEpisodes,
                  episodes: episodes,
                  currentEpisodeIndex: feedItem.episodeIndex,
                  watchedThroughIndex: watchedThroughIndex,
                  isFavorite: isFavorite,
                  onPlay: onPlay,
                  onSelectEpisode: onSelectEpisode,
                  onToggleFavorite: onToggleFavorite)
    }

    private var episodeText: String? {
        ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: totalEpisodes, remarks: item.remarks)
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                header
                actionRow
                if let description = item.description,
                   !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("简介")
                            .font(MMDesign.Typography.scaled(size: 15, weight: .semibold,
                                                             relativeTo: .subheadline))
                            .foregroundColor(MMDesign.textPrimary)
                            .mmAccessibilityHeader()
                        Text(description)
                            .font(MMDesign.Typography.body)
                            .foregroundColor(MMDesign.textSecondary)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                episodeSection
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, 20)
            .padding(.bottom, MMDesign.Layout.sheetBottomInset)
            .mmReadableContentWidth()
        }
        .background(MMDesign.bgSheet.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            PosterView(urlString: item.posterURL, maxPixel: 360)
                .frame(width: 84)
                .overlay(alignment: .topLeading) {
                    ShortDramaBadge().padding(6)
                }
                .mmDecorative()
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title)
                    .font(MMDesign.Typography.scaled(size: 20, weight: .bold,
                                                     relativeTo: .title3))
                    .foregroundColor(MMDesign.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .mmAccessibilityHeader()
                Text(metaLine)
                    .font(MMDesign.Typography.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let episodeText {
                    Text(episodeText)
                        .font(MMDesign.Typography.scaled(size: 12.5, weight: .semibold,
                                                         relativeTo: .caption))
                        .foregroundColor(MMDesign.textPrimary)
                }
            }
            Spacer(minLength: 0)
            MMGlassCircleButton(systemImage: "xmark",
                                accessibilityLabel: "关闭") { dismiss() }
        }
        .accessibilityElement(children: .contain)
    }

    private var metaLine: String {
        [source.name, item.typeName, item.year, item.area]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var actionRow: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
                onPlay()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(MMDesign.Typography.scaled(size: 13, weight: .semibold,
                                                         relativeTo: .footnote))
                    Text(currentEpisodeIndex > 0
                         ? "继续看第\(currentEpisodeIndex + 1)集" : "立即播放")
                        .font(MMDesign.Typography.scaled(size: 15, weight: .semibold,
                                                         relativeTo: .subheadline))
                }
                .foregroundColor(MMDesign.onInk)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(MMDesign.ink, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(MMPressStyle(scale: 0.98))
            .accessibilityLabel(currentEpisodeIndex > 0
                                ? "继续看第\(currentEpisodeIndex + 1)集" : "立即播放")

            Button {
                favorite = onToggleFavorite()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: favorite ? "heart.fill" : "heart")
                        .font(MMDesign.Typography.scaled(size: 14, weight: .semibold,
                                                         relativeTo: .footnote))
                    Text(favorite ? "已追剧" : "追剧")
                        .font(MMDesign.Typography.scaled(size: 15, weight: .semibold,
                                                         relativeTo: .subheadline))
                }
                .foregroundColor(MMDesign.textPrimary)
                .padding(.horizontal, 20)
                .frame(minHeight: 50)
                .mmGlass(radius: 25)
                .contentShape(Capsule())
            }
            .buttonStyle(MMPressStyle(scale: 0.98))
            .accessibilityLabel(favorite ? "已追剧，点按取消" : "追剧")
            .accessibilityValue(favorite ? "已选中" : "未选中")
        }
    }

    @ViewBuilder
    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("选集")
                    .font(MMDesign.Typography.scaled(size: 15, weight: .semibold,
                                                     relativeTo: .subheadline))
                    .foregroundColor(MMDesign.textPrimary)
                    .mmAccessibilityHeader()
                Spacer()
                if let episodeText {
                    Text(episodeText)
                        .font(MMDesign.Typography.caption)
                        .foregroundColor(MMDesign.textTertiary)
                }
            }
            if episodes.isEmpty {
                // 集表未注入：不编造集数格子，回 Feed 抽屉选集。
                Button {
                    dismiss()
                    onPlay()
                } label: {
                    HStack {
                        Text("在播放页选集")
                            .font(MMDesign.Typography.body)
                            .foregroundColor(MMDesign.textPrimary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(MMDesign.Typography.caption)
                            .foregroundColor(MMDesign.textTertiary)
                            .mmDecorative()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .mmGlass(radius: MMDesign.Radius.episode)
                    .contentShape(RoundedRectangle(
                        cornerRadius: MMDesign.Radius.episode, style: .continuous))
                }
                .buttonStyle(MMPressStyle(scale: 0.98))
                .accessibilityLabel("在播放页选集")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 10)],
                          spacing: 10) {
                    ForEach(Array(episodes.enumerated()), id: \.offset) { index, episode in
                        episodeCell(index: index, episode: episode)
                    }
                }
            }
        }
    }

    private func episodeCell(index: Int, episode: PlayEpisode) -> some View {
        let isCurrent = index == currentEpisodeIndex
        let isWatched = watchedThroughIndex.map { index <= $0 } ?? false
        return Button {
            dismiss()
            if let onSelectEpisode {
                onSelectEpisode(index)
            } else {
                onPlay()
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Text("\(index + 1)")
                    .font(MMDesign.Typography.scaled(
                        size: 14,
                        weight: isCurrent ? .bold : .medium,
                        relativeTo: .subheadline))
                    .foregroundColor(isCurrent ? MMDesign.onInk
                                     : isWatched ? MMDesign.textTertiary
                                     : MMDesign.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(isCurrent ? MMDesign.ink : MMDesign.bgSubtle,
                                in: RoundedRectangle(
                                    cornerRadius: MMDesign.Radius.episode,
                                    style: .continuous))
                    .contentShape(RoundedRectangle(
                        cornerRadius: MMDesign.Radius.episode, style: .continuous))
                if isWatched && !isCurrent {
                    Image(systemName: "checkmark")
                        .font(MMDesign.Typography.scaled(size: 8, weight: .bold,
                                                         relativeTo: .caption2))
                        .foregroundColor(MMDesign.textTertiary)
                        .padding(5)
                        .mmDecorative()
                }
            }
        }
        .buttonStyle(MMPressStyle(scale: 0.96))
        .accessibilityLabel(episodeAccessibilityLabel(
            index: index, episode: episode,
            isCurrent: isCurrent, isWatched: isWatched))
    }

    private func episodeAccessibilityLabel(index: Int,
                                           episode: PlayEpisode,
                                           isCurrent: Bool,
                                           isWatched: Bool) -> String {
        var parts = ["第\(index + 1)集"]
        if episode.title != "\(index + 1)", !episode.title.isEmpty {
            parts.append(episode.title)
        }
        if isCurrent { parts.append("正在看") }
        else if isWatched { parts.append("已看") }
        return parts.joined(separator: "，")
    }
}

// MARK: - 跨模式点按进短剧形态（搜索/收藏/历史/首页接着看）

/// 跨模式面点短剧条目的打开目标：带续播集号与进度，
/// 历史条目从看到的那集续，收藏/搜索从历史记录续（无则首集）。
struct ShortDramaModeTarget: Identifiable {
    let item: MediaItem
    let source: SourceConfig
    var episodeIndex: Int = 0
    var resumeSeconds: Double = 0
    var id: String { "\(source.id.uuidString)|\(item.id)" }

    /// 从历史记录组装（收藏/搜索无历史时 episodeIndex=0）。
    static func make(item: MediaItem, source: SourceConfig,
                     history: HistoryRecord?) -> ShortDramaModeTarget {
        ShortDramaModeTarget(
            item: item, source: source,
            episodeIndex: ShortDramaFormPolicy.watchedEpisodeIndex(
                episodeTitle: history?.episodeTitle) ?? 0,
            resumeSeconds: history?.positionSeconds ?? 0)
    }
}

/// 单条供给：只喂被点中的这一部剧，解析/集表复用
/// ShortDramaLiveProvider 的去重与短缓存，不新造播放路径。
/// loadFeed 不召回其它源——跨模式点按只进这一部剧的短剧
/// 形态，不把短剧 Tab 的整流供给搬到搜索/收藏面。
final class ShortDramaSingleItemProvider: ShortDramaFeedProviding {
    private let feedItem: ShortDramaFeedItem
    private let resolver = ShortDramaLiveProvider()

    init(target: ShortDramaModeTarget) {
        feedItem = ShortDramaFeedItem(
            id: target.id,
            source: target.source,
            item: target.item,
            episodeIndex: target.episodeIndex,
            totalEpisodes: ShortDramaClassifier.episodeCount(
                fromRemarks: target.item.remarks),
            resumeSeconds: target.resumeSeconds)
    }

    func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
        ShortDramaFeedPage(items: [feedItem])
    }

    func resolvePlayable(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        try await resolver.resolvePlayable(item)
    }

    func episodes(for item: ShortDramaFeedItem) async throws
        -> [ShortDramaFeedEpisodeRef] {
        try await resolver.episodes(for: item)
    }
}

/// 短剧形态全屏呈现（fullScreenCover 内容）：复用短剧 Tab 的
/// Feed 视图（竖屏沉浸/选集/剧集模式/信息 sheet 全套），
/// 供给只有被点中的一部剧；左上关闭钮回跨模式面。
/// 关闭钮压在 Feed 顶栏下方左侧，不与频道/剧场/刷新抢位。
struct ShortDramaModeCover: View {
    let target: ShortDramaModeTarget
    @Environment(\.dismiss) private var dismiss
    @State private var provider: ShortDramaSingleItemProvider

    init(target: ShortDramaModeTarget) {
        self.target = target
        _provider = State(initialValue: ShortDramaSingleItemProvider(
            target: target))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ShortDramaView(provider: provider)
            MMGlassCircleButton(systemImage: "xmark",
                                accessibilityLabel: "关闭短剧",
                                accessibilityHint: "返回上一页",
                                dark: true) { dismiss() }
                .padding(.leading, MMDesign.Space.page)
                .padding(.top, 132)
        }
        .background(Color.black.ignoresSafeArea())
    }
}
