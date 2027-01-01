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
    /// 解析不出返回 nil。只认明确集号形态「第12集」「12」
    /// 「12集」「EP12」；总集数文案（全47集/更新至47集/共47集）
    /// 不是当前集，绝不能解析成最后一集续播（S6）；画质/年份等
    /// 任意内嵌数字（HD1080）也不认。
    static func watchedEpisodeIndex(episodeTitle: String?) -> Int? {
        guard let episodeTitle else { return nil }
        let title = episodeTitle.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        func validIndex(_ value: Int) -> Int? {
            (1...2000).contains(value) ? value - 1 : nil
        }
        func leadingNumber(_ text: Substring) -> (value: Int, rest: Substring)? {
            var digits = ""
            var index = text.startIndex
            while index < text.endIndex, text[index].isNumber {
                digits.append(text[index])
                index = text.index(after: index)
            }
            guard let value = Int(digits) else { return nil }
            return (value, text[index...])
        }

        // 「第N集/话/期」：逐个「第」找集号形态，季号
        // （第1季第47集）不抢先。
        var searchFrom = title.startIndex
        while let marker = title[searchFrom...].firstIndex(of: "第") {
            let after = title[title.index(after: marker)...]
            if let parsed = leadingNumber(after),
               let unit = parsed.rest.first,
               unit == "集" || unit == "话" || unit == "期" {
                return validIndex(parsed.value)
            }
            searchFrom = title.index(after: marker)
        }
        // 无「第N集」时，总集数/更新文案一律不算集号。
        if title.contains("更新至") || title.hasPrefix("全")
            || title.hasPrefix("共") {
            return nil
        }
        // EP12 / E12 / S01E12（大小写不敏感，集号紧跟 E）。
        let upper = title.uppercased()
        for prefix in ["EP", "E"] where upper.hasPrefix(prefix) {
            let rest = upper.dropFirst(prefix.count)
            if let parsed = leadingNumber(rest) {
                return validIndex(parsed.value)
            }
        }
        if upper.hasPrefix("S"),
           let season = leadingNumber(upper.dropFirst()),
           season.rest.hasPrefix("E"),
           let parsed = leadingNumber(season.rest.dropFirst()) {
            return validIndex(parsed.value)
        }
        // 裸集号「12」或「12集」：数字须在标题开头。
        if let parsed = leadingNumber(title[...]) {
            let rest = parsed.rest.trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || rest.hasPrefix("集")
                || rest.hasPrefix("话") {
                return validIndex(parsed.value)
            }
        }
        return nil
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
    /// 历史数据——短剧 Tab 追剧与收藏/历史总页仍可见；全是
    /// 短剧时返回空，首页整区隐藏不留空壳。
    ///
    /// 判定以播放模式打标为准（2026-12-23 22:45 真机漏检根因：
    /// 只按源类型/条目信号判定，普通源短剧信号弱漏进主页）：
    /// 短剧 Tab 播放写入的历史标 .shortDrama 一律过滤，不分源；
    /// 影视详情写入的 .series 保留，但条目本身已确认短剧形态
    /// （专用源/confirmed）仍过滤——主页不展示短剧记录与从哪
    /// 个入口播的无关。存量无标记录走
    /// isLegacyShortDramaHistory 启发式，宁可多过滤主页展示。
    static func homeHistoryEntries(
        _ entries: [(record: HistoryRecord, source: SourceConfig)]
    ) -> [(record: HistoryRecord, source: SourceConfig)] {
        entries.filter {
            !isShortDramaHistory(record: $0.record, source: $0.source)
        }
    }

    /// 历史条目是否短剧观看记录（主页过滤专用，比条目形态
    /// 判定更严：历史有播放模式与真实时长可用）。
    static func isShortDramaHistory(record: HistoryRecord,
                                    source: SourceConfig?) -> Bool {
        switch record.playbackMode {
        case .shortDrama: return true
        case .series:
            return isShortDramaForm(item: record.item, source: source)
        case nil: break
        }
        return isLegacyShortDramaHistory(record: record, source: source)
    }

    /// 存量无标历史启发式（打标上线前写入的记录）：
    /// - 专用短剧源整源算短剧；
    /// - typeName 明示电影/电视剧/综艺/纪录片/动漫/直播且不含
    ///   短剧词 → 影视剧保留（防误杀长剧/电影）；
    /// - 分类器 candidate 及以上（typeName 短剧词、标题词+集数
    ///   等）算短剧——主页历史口径比首页条目更严，candidate
    ///   不再保留；标题本身含短剧强/中关键词也算（模拟器实测
    ///   《短剧画江湖…》标题词单独只有 25 分 rejected 漏过，
    ///   负向形态已在上一步保护《短剧之王》这类电影）；
    /// - 单集真实时长 ≤12 分钟且集名是剧集形态（第N集等）算
    ///   短剧：短剧单集多为 1–7 分钟，影视剧单集/电影远长于
    ///   此；时长未知（0）不靠此条；
    /// - remarks 集数 ≥80 且无负向形态算短剧（短剧常见
    ///   80–100 集；长剧有 typeName 负向保护，见上）。
    /// 误杀代价仅主页不展示该条，历史数据与总页入口不受影响。
    static func isLegacyShortDramaHistory(record: HistoryRecord,
                                          source: SourceConfig?) -> Bool {
        let item = record.item
        if isDedicatedShortDramaSource(source) { return true }
        // 电影负向保护最强：《短剧之王》这类标题蹭词的电影保留。
        if let typeName = item.typeName, typeName.contains("电影"),
           ShortDramaClassifier.keywordLevel(typeName) == nil {
            return false
        }
        // 标题强关键词（短剧/微短剧/竖屏剧）压过电视剧/动漫等
        // 负向形态：漫剧/短剧形态常挂动漫分类。
        if ShortDramaClassifier.keywordLevel(item.title) == 0 {
            return true
        }
        if hasNegativeForm(item: item) { return false }
        let classification = ShortDramaClassifier.classify(item: item)
        if classification.tier != .rejected { return true }
        if ShortDramaClassifier.keywordLevel(item.title) != nil {
            return true
        }
        if record.durationSeconds > 0,
           record.durationSeconds <= 12 * 60,
           ShortDramaFormPolicy.watchedEpisodeIndex(
               episodeTitle: record.episodeTitle) != nil {
            return true
        }
        if let episodes = classification.episodeCount, episodes >= 80 {
            return true
        }
        return false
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
                if let description = item.displayDescription,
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
        // 与 Feed/剧场同一续播口径（UX-01）：集号解析不到时
        // 秒数一并归零，不把历史集进度 seek 到首集。
        let resume = ShortDramaFeedLogic.resumePlacement(
            episodeTitle: history?.episodeTitle,
            positionSeconds: history?.positionSeconds,
            totalEpisodes: ShortDramaClassifier.episodeCount(
                fromRemarks: item.remarks))
        return ShortDramaModeTarget(
            item: item, source: source,
            episodeIndex: resume.episodeIndex,
            resumeSeconds: resume.resumeSeconds)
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
