import Foundation

// MARK: - 短剧数据层（纯逻辑，线A）
//
// 只依赖 Foundation 与 Models / CrossSourceGovernance 值类型，不引用
// SwiftUI / AppStore / 播放器。Feed UI（线C）消费本文件的模型与决策，
// 网络一律经 ShortDramaAggregator 复用既有 SourceEngine，不新造网络栈。
//
// 供给现实（2026-12-23 代码盘点，基线 c0a6143）：
// - MediaItem 没有竖屏/宽高比/集数字段。集数只能从 remarks 解析
//   （插件源 mapItems 把 total_episodes 写成「全N集/更新至N集」，
//   CMS 的 vod_remarks 同形态）；竖屏只能在播放拿到真实像素尺寸后
//   实测（PlayerEngine.VideoStreamInfo），列表阶段一律「未知」，
//   不许凭海报比例或分类名声称竖屏。
// - 因此识别是信号打分：分类名/专题名是强信号，typeName/tags、
//   标题关键词、集数、完结标记是辅助信号；分档 confirmed / candidate，
//   Feed 默认只播 confirmed，candidate 供供给不足时降级填充并明示。

// MARK: 识别信号与分档

enum ShortDramaSignal: Codable, Equatable, Hashable {
    /// 所在分类名命中（如「短剧」「AI短剧」「微短剧」）。
    case category(String)
    /// 插件专题名命中。
    case topic(String)
    /// typeName / tags 命中。
    case typeName(String)
    /// 标题本身含短剧关键词。
    case titleKeyword
    /// 经「短剧」关键词搜索兜底召回（弱信号，单独只到 candidate）。
    case searchKeyword(String)
    /// remarks 解析出的集数。
    case episodeCount(Int)
    /// remarks 标记已完结。
    case finished
    /// 海报为竖版比例（仅辅助：电影海报也多为竖版，不能单独定性）。
    case portraitPoster
}

enum ShortDramaTier: String, Codable, Equatable {
    case confirmed
    case candidate
    case rejected
}

struct ShortDramaClassification: Codable, Equatable {
    var score: Int
    var signals: [ShortDramaSignal]
    var episodeCount: Int?
    var isFinished: Bool

    var tier: ShortDramaTier {
        if score >= ShortDramaClassifier.confirmedThreshold { return .confirmed }
        if score >= ShortDramaClassifier.candidateThreshold { return .candidate }
        return .rejected
    }
}

enum ShortDramaClassifier {
    static let confirmedThreshold = 55
    static let candidateThreshold = 30

    /// 强关键词：出现即基本定性（分类/专题语境下）。
    static let strongKeywords = ["微短剧", "短剧", "竖屏剧"]
    /// 中关键词：多为短剧形态，但需辅助信号才 confirmed。
    static let mediumKeywords = ["竖屏", "漫剧", "动态漫", "短视频剧"]
    /// 负向分类：明确是长剧/电影等品类时压分，避免集数信号误判。
    static let negativeCategoryKeywords = ["电影", "电视剧", "综艺", "纪录片", "动漫", "直播"]

    static func isShortCategory(_ name: String) -> Bool {
        keywordLevel(name) != nil
    }

    /// 0 = 强，1 = 中，nil = 未命中。先查强后查中（「竖屏剧」含「竖屏」）。
    static func keywordLevel(_ text: String) -> Int? {
        if strongKeywords.contains(where: { text.contains($0) }) { return 0 }
        if mediumKeywords.contains(where: { text.contains($0) }) { return 1 }
        return nil
    }

    /// remarks 集数解析：「全80集」「更新至12集」「第12集」「80集全」。
    /// 取「集」字前最近的整数；无集数返回 nil（不猜）。
    static func episodeCount(fromRemarks remarks: String?) -> Int? {
        guard let remarks, remarks.contains("集") else { return nil }
        var best: Int?
        var digits = ""
        for ch in remarks {
            if ch.isNumber {
                digits.append(ch)
            } else {
                if ch == "集", let value = Int(digits), value > 0 {
                    best = value
                }
                digits = ""
            }
        }
        return best
    }

    static func isFinished(remarks: String?) -> Bool {
        guard let remarks else { return false }
        return remarks.contains("已完结") || remarks.contains("全集")
            || (remarks.hasPrefix("全") && remarks.contains("集"))
    }

    /// 对单个条目打分。categoryName/topicTitle 为条目被召回时所处的
    /// 分类/专题（home 推荐流为 nil）；searchKeyword 非 nil 表示经
    /// 关键词搜索兜底召回；posterAspectRatio = 宽/高，未知传 nil。
    static func classify(item: MediaItem,
                         categoryName: String? = nil,
                         topicTitle: String? = nil,
                         searchKeyword: String? = nil,
                         posterAspectRatio: Double? = nil) -> ShortDramaClassification {
        var score = 0
        var signals: [ShortDramaSignal] = []

        if let categoryName {
            switch keywordLevel(categoryName) {
            case 0:
                score += 60
                signals.append(.category(categoryName))
            case 1:
                score += 40
                signals.append(.category(categoryName))
            default:
                if negativeCategoryKeywords.contains(where: { categoryName.contains($0) }) {
                    score -= 40
                }
            }
        }
        if let topicTitle, let level = keywordLevel(topicTitle) {
            score += level == 0 ? 55 : 35
            signals.append(.topic(topicTitle))
        }
        if let typeName = item.typeName, let level = keywordLevel(typeName) {
            score += level == 0 ? 45 : 25
            signals.append(.typeName(typeName))
        }
        if keywordLevel(item.title) != nil {
            score += 25
            signals.append(.titleKeyword)
        }
        if let searchKeyword, !searchKeyword.isEmpty {
            score += 30
            signals.append(.searchKeyword(searchKeyword))
        }
        let episodes = episodeCount(fromRemarks: item.remarks)
        if let episodes {
            // 长剧也常有 40+ 集：集数只作辅助，单独最高 20 分，
            // home 推荐流里的长剧靠集数+完结也到不了 candidate。
            if episodes >= 20 { score += 15 }
            if episodes >= 50 { score += 5 }
            if episodes >= 20 { signals.append(.episodeCount(episodes)) }
        }
        let finished = isFinished(remarks: item.remarks)
        if finished {
            score += 5
            signals.append(.finished)
        }
        if let posterAspectRatio, posterAspectRatio > 0, posterAspectRatio < 0.8 {
            score += 10
            signals.append(.portraitPoster)
        }
        return ShortDramaClassification(score: score, signals: signals,
                                        episodeCount: episodes,
                                        isFinished: finished)
    }
}

// MARK: Feed 条目（跨源去重后）

/// 同名多源合并后的一条短剧。entries 保留全部源入口（健康分降序），
/// 播放失败时线C 按 entries 顺序换源重试，不必重新聚合。
struct ShortDramaItem: Identifiable, Codable, Equatable {
    /// 去重键（归一化标题 + 年份），跨刷新稳定，可作 SwiftUI id。
    var id: String { dedupKey }
    var dedupKey: String
    var title: String
    var posterURL: String?
    var remarks: String?
    var year: String?
    var episodeCount: Int?
    var isFinished: Bool
    var score: Int
    var signals: [ShortDramaSignal]
    var entries: [Entry]
    /// 首次出现序号：慢源后到只追加入口，不打乱已展示顺序。
    var firstSeenIndex: Int

    var tier: ShortDramaTier {
        if score >= ShortDramaClassifier.confirmedThreshold { return .confirmed }
        if score >= ShortDramaClassifier.candidateThreshold { return .candidate }
        return .rejected
    }

    /// 首选播放入口（健康最优源）。
    var primaryEntry: Entry? { entries.first }

    struct Entry: Identifiable, Codable, Equatable {
        var id: String { "\(sourceId.uuidString)|\(item.id)" }
        var sourceId: UUID
        var sourceName: String
        var sourceOrder: Int
        var item: MediaItem
        /// 召回时所处分类/专题名（无则 nil），供审计与调试展示。
        var categoryName: String?
        var score: Int
        var healthScore: Double
    }
}

/// 单源一轮召回的结果分类：失败与无供给必须分开（同聚合搜索治理）。
enum ShortDramaSourceOutcome: Equatable {
    case hits([ShortDramaCandidate])
    case empty
    case failed(String)
}

/// 合并前的单源候选条目。
struct ShortDramaCandidate: Equatable {
    var item: MediaItem
    var categoryName: String?
    var classification: ShortDramaClassification
}

/// 单源供给指标（探针/审计用，只记计数与分类名，不记地址与凭证）。
struct ShortDramaSourceMetrics: Codable, Equatable {
    var categoriesTotal: Int = 0
    var matchedCategoryNames: [String] = []
    var topicsTotal: Int = 0
    var matchedTopicCount: Int = 0
    /// 本轮实际扫过的条目数（home+分类+专题+搜索，去重前）。
    var scannedItems: Int = 0
    var keptItems: Int = 0
    var confirmedItems: Int = 0
    var candidateItems: Int = 0
    var searchFallbackUsed: Bool = false
    /// 子请求失败数（某分类/专题失败但整源未失败）。
    var partialFailures: Int = 0
    var latencySeconds: Double = 0
}

struct ShortDramaSourceBatch {
    var sourceId: UUID
    var sourceName: String
    var sourceKind: SourceKind
    var sourceOrder: Int
    var outcome: ShortDramaSourceOutcome
    var metrics: ShortDramaSourceMetrics
}

struct ShortDramaFeedSummary: Codable, Equatable {
    var totalSources: Int = 0
    var hitSources: Int = 0
    var emptySources: Int = 0
    var failedSources: Int = 0
    var itemCount: Int = 0
    var confirmedCount: Int = 0
    var candidateCount: Int = 0

    /// 部分失败明示文案；全部成功或全部失败时为 nil
    /// （全部失败走空状态机 .allFailed，不与部分失败混同）。
    var partialFailureNotice: String? {
        guard failedSources > 0, hitSources > 0 else { return nil }
        return "\(failedSources) 个源无响应，其余结果如下"
    }
}

// MARK: 跨源合并（纯逻辑）

enum ShortDramaMerger {
    /// 去重键：归一化标题 + 年份（复用聚合搜索的 TitleNormalizer，
    /// 季/部语义字保留，第一季与第二季不合并）。
    static func dedupKey(for item: MediaItem) -> String {
        TitleNormalizer.normalize(item.title) + "|" + TitleNormalizer.yearKey(item.year)
    }

    /// 合并多源批次：同名多源一张卡，入口按健康分降序；
    /// 卡序按（分档、分数、有海报、集数、首现序号）确定性排序。
    /// existing 传入上一轮结果时保留其 firstSeenIndex，慢源后到
    /// 只追加入口不打乱已读顺序（同聚合搜索 stabilize 语义）。
    static func merge(batches: [ShortDramaSourceBatch],
                      health: [UUID: SourceHealth] = [:],
                      existing: [ShortDramaItem] = [])
        -> (items: [ShortDramaItem], summary: ShortDramaFeedSummary) {
        var summary = ShortDramaFeedSummary()
        summary.totalSources = batches.count

        var seenIndexByKey: [String: Int] = [:]
        for item in existing { seenIndexByKey[item.dedupKey] = item.firstSeenIndex }
        var nextIndex = (existing.map(\.firstSeenIndex).max() ?? -1) + 1

        var byKey: [String: ShortDramaItem] = [:]
        var orderedKeys: [String] = []

        // 按源原始顺序处理，保证 firstSeenIndex 与批次到达顺序无关、可复现。
        let sortedBatches = batches.sorted {
            ($0.sourceOrder, $0.sourceName) < ($1.sourceOrder, $1.sourceName)
        }
        for batch in sortedBatches {
            switch batch.outcome {
            case .failed:
                summary.failedSources += 1
            case .empty:
                summary.emptySources += 1
            case .hits(let candidates):
                if candidates.isEmpty {
                    summary.emptySources += 1
                    continue
                }
                summary.hitSources += 1
                let healthScore = health[batch.sourceId]?.score ?? SourceHealth().score
                for candidate in candidates {
                    let key = dedupKey(for: candidate.item)
                    let entry = ShortDramaItem.Entry(
                        sourceId: batch.sourceId,
                        sourceName: batch.sourceName,
                        sourceOrder: batch.sourceOrder,
                        item: candidate.item,
                        categoryName: candidate.categoryName,
                        score: candidate.classification.score,
                        healthScore: healthScore)
                    if var card = byKey[key] {
                        if !card.entries.contains(where: { $0.id == entry.id }) {
                            card.entries.append(entry)
                        }
                        // 代表字段取信息更全的一条：分数高、海报有、集数大。
                        if candidate.classification.score > card.score {
                            card.score = candidate.classification.score
                            card.signals = candidate.classification.signals
                        }
                        if card.posterURL == nil { card.posterURL = candidate.item.posterURL }
                        if card.remarks == nil { card.remarks = candidate.item.remarks }
                        if card.year == nil { card.year = candidate.item.year }
                        if let episodes = candidate.classification.episodeCount,
                           episodes > (card.episodeCount ?? 0) {
                            card.episodeCount = episodes
                        }
                        card.isFinished = card.isFinished
                            || candidate.classification.isFinished
                        byKey[key] = card
                    } else {
                        let index: Int
                        if let seen = seenIndexByKey[key] {
                            index = seen
                        } else {
                            index = nextIndex
                            nextIndex += 1
                        }
                        byKey[key] = ShortDramaItem(
                            dedupKey: key,
                            title: candidate.item.title,
                            posterURL: candidate.item.posterURL,
                            remarks: candidate.item.remarks,
                            year: candidate.item.year,
                            episodeCount: candidate.classification.episodeCount,
                            isFinished: candidate.classification.isFinished,
                            score: candidate.classification.score,
                            signals: candidate.classification.signals,
                            entries: [entry],
                            firstSeenIndex: index)
                        orderedKeys.append(key)
                    }
                }
            }
        }

        var items = orderedKeys.compactMap { byKey[$0] }
        for index in items.indices {
            items[index].entries.sort {
                ($0.healthScore, -$0.sourceOrder, $0.score)
                    > ($1.healthScore, -$1.sourceOrder, $1.score)
            }
        }
        items.sort(by: rankBefore)
        summary.itemCount = items.count
        summary.confirmedCount = items.filter { $0.tier == .confirmed }.count
        summary.candidateCount = items.filter { $0.tier == .candidate }.count
        return (items, summary)
    }

    /// Feed 排序：confirmed 在前；同档分数高、有海报、集数多者靠前；
    /// 全部相同时按首现序号稳定。无更新时间字段，不假装按新鲜度排序。
    static func rankBefore(_ a: ShortDramaItem, _ b: ShortDramaItem) -> Bool {
        if a.tier != b.tier { return a.tier == .confirmed }
        if a.score != b.score { return a.score > b.score }
        let aPoster = a.posterURL != nil, bPoster = b.posterURL != nil
        if aPoster != bPoster { return aPoster }
        let aEpisodes = a.episodeCount ?? 0, bEpisodes = b.episodeCount ?? 0
        if aEpisodes != bEpisodes { return aEpisodes > bEpisodes }
        return a.firstSeenIndex < b.firstSeenIndex
    }

    /// 源多样性重排：同一首选源的条目不连续霸屏，按源轮转取条，
    /// 档内相对顺序不变。Feed 首屏建议用此序，审计/列表用 rankBefore 序。
    static func diversified(_ items: [ShortDramaItem]) -> [ShortDramaItem] {
        var queues: [UUID: [ShortDramaItem]] = [:]
        var sourceOrder: [UUID] = []
        for item in items {
            let key = item.primaryEntry?.sourceId ?? UUID()
            if queues[key] == nil { sourceOrder.append(key) }
            queues[key, default: []].append(item)
        }
        var result: [ShortDramaItem] = []
        var round = 0
        while result.count < items.count {
            var progressed = false
            for key in sourceOrder {
                guard let queue = queues[key], round < queue.count else { continue }
                result.append(queue[round])
                progressed = true
            }
            if !progressed { break }
            round += 1
        }
        return result
    }
}

// MARK: 集引用（详情 -> 可播集）

/// 一集的可播引用：线C 拿它调既有引擎 play(config:episode:)，
/// 或进详情页。key 只含源/条目/集 id，不含 urlHint（可能带凭证，
/// 禁止进日志）。episode 本体含 urlHint，只在内存与既有历史记录
/// 语义下使用，不新增落盘。
struct ShortDramaEpisodeRef: Identifiable, Equatable {
    var id: String { key }
    var sourceId: UUID
    var itemId: String
    var lineId: String
    var lineName: String
    var episode: PlayEpisode
    /// 解析出的集号（第N集/EPn/纯数字/中文数字），解析不出为 nil。
    var episodeNumber: Int?
    /// 在所属线路内的下标（0 起），下一集预取按下标推进。
    var indexInLine: Int

    var key: String { "\(sourceId.uuidString)|\(itemId)|\(episode.id)" }

    /// 从详情选首选线路（集数最多者，平局取首线；空线路跳过）
    /// 并展开为集引用。无可播集返回空数组。
    static func refs(sourceId: UUID, detail: MediaDetail) -> [ShortDramaEpisodeRef] {
        guard let line = preferredLine(in: detail) else { return [] }
        return refs(sourceId: sourceId, itemId: detail.item.id, line: line)
    }

    static func refs(sourceId: UUID, itemId: String,
                     line: PlayLine) -> [ShortDramaEpisodeRef] {
        line.episodes.enumerated().map { index, episode in
            ShortDramaEpisodeRef(sourceId: sourceId, itemId: itemId,
                                 lineId: line.id, lineName: line.name,
                                 episode: episode,
                                 episodeNumber: episodeNumber(fromTitle: episode.title),
                                 indexInLine: index)
        }
    }

    static func preferredLine(in detail: MediaDetail) -> PlayLine? {
        detail.lines
            .filter { !$0.episodes.isEmpty }
            .max { $0.episodes.count < $1.episodes.count }
    }

    /// 集号解析：「第12集」「EP12」「12」「第十二集」。
    static func episodeNumber(fromTitle title: String) -> Int? {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        // 第X集：X 为阿拉伯或中文数字。
        if let start = trimmed.firstIndex(of: "第"),
           let end = trimmed[trimmed.index(after: start)...].firstIndex(of: "集") {
            let inner = String(trimmed[trimmed.index(after: start)..<end])
            if let value = Int(inner) { return value }
            if let value = chineseNumber(inner) { return value }
        }
        // EPn / 纯数字 / n集。
        var digits = ""
        for ch in trimmed {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        if let value = Int(digits), value > 0,
           trimmed.count <= digits.count + 3 {
            return value
        }
        return nil
    }

    /// 中文数字 1...999（十/百组合），解析不出返回 nil。
    static func chineseNumber(_ text: String) -> Int? {
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2,
                                        "三": 3, "四": 4, "五": 5, "六": 6,
                                        "七": 7, "八": 8, "九": 9]
        var total = 0
        var current = 0
        var sawAny = false
        for ch in text {
            if let digit = digits[ch] {
                current = digit
                sawAny = true
            } else if ch == "十" {
                total += (current == 0 ? 1 : current) * 10
                current = 0
                sawAny = true
            } else if ch == "百" {
                total += (current == 0 ? 1 : current) * 100
                current = 0
                sawAny = true
            } else {
                return nil
            }
        }
        guard sawAny else { return nil }
        return total + current
    }
}

// MARK: Feed 空状态状态机（纯逻辑）

enum ShortDramaEmptyReason: Equatable {
    /// 没有任何可用源（未导入/全禁用/引擎待接入）。
    case noSources
    /// 源都响应了，但没找到短剧供给。
    case noSupply
    /// 全部源失败（与「无供给」分开，UI 给重试而非引导导入）。
    case allFailed
}

enum ShortDramaFeedState: Equatable {
    case idle
    /// loading 时保留已有条数：刷新不闪空，UI 据此决定骨架或保留列表。
    case loading(previousCount: Int)
    case ready(count: Int, hasMore: Bool, failedSourceCount: Int)
    case empty(ShortDramaEmptyReason)
    case failed(message: String)
}

enum ShortDramaFeedEvent: Equatable {
    case start(sourceCount: Int)
    case loadMoreStart
    case finished(itemCount: Int, failedSources: Int, totalSources: Int, hasMore: Bool)
    case failed(message: String)
    case reset
}

enum ShortDramaFeedStateMachine {
    static func reduce(_ state: ShortDramaFeedState,
                       _ event: ShortDramaFeedEvent) -> ShortDramaFeedState {
        switch event {
        case .reset:
            return .idle
        case .start(let sourceCount):
            if sourceCount <= 0 { return .empty(.noSources) }
            if case .ready(let count, _, _) = state {
                return .loading(previousCount: count)
            }
            if case .loading(let previous) = state {
                return .loading(previousCount: previous)
            }
            return .loading(previousCount: 0)
        case .loadMoreStart:
            // 只有 ready 且 hasMore 才进入加载更多；其余状态忽略防重入。
            if case .ready(let count, true, _) = state {
                return .loading(previousCount: count)
            }
            return state
        case .finished(let itemCount, let failedSources, let totalSources, let hasMore):
            if itemCount > 0 {
                return .ready(count: itemCount, hasMore: hasMore,
                              failedSourceCount: failedSources)
            }
            if totalSources > 0, failedSources >= totalSources {
                return .empty(.allFailed)
            }
            if totalSources <= 0 { return .empty(.noSources) }
            return .empty(.noSupply)
        case .failed(let message):
            // 已有内容时刷新失败不打回空屏，保留 ready。
            if case .loading(let previous) = state, previous > 0 {
                return .ready(count: previous, hasMore: false, failedSourceCount: 0)
            }
            return .failed(message: message)
        }
    }
}

// MARK: 失败跳过

/// 播放失败记忆（内存态）：条目级与集级分开。Feed 自动下滑时
/// 跳过已失败条目；连续失败达上限停住并明示，不无限空转刷源。
struct ShortDramaFailureTracker: Equatable {
    var failedItemKeys: Set<String> = []
    var failedEpisodeKeys: Set<String> = []
    var consecutiveFailures: Int = 0
    var maxConsecutiveFailures: Int = 3

    var shouldStopAutoAdvance: Bool {
        consecutiveFailures >= maxConsecutiveFailures
    }

    mutating func recordItemFailure(_ item: ShortDramaItem) {
        failedItemKeys.insert(item.dedupKey)
        consecutiveFailures += 1
    }

    mutating func recordEpisodeFailure(_ ref: ShortDramaEpisodeRef) {
        failedEpisodeKeys.insert(ref.key)
        consecutiveFailures += 1
    }

    mutating func recordSuccess() {
        consecutiveFailures = 0
    }

    /// 从 currentIndex 之后找下一条未失败条目的下标；无则 nil。
    func nextPlayableIndex(in items: [ShortDramaItem],
                           after currentIndex: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        var index = currentIndex + 1
        while index < items.count {
            if !failedItemKeys.contains(items[index].dedupKey) { return index }
            index += 1
        }
        return nil
    }

    /// 同剧下一集（跳过已失败集）；无则 nil 表示该剧播完/全失败。
    func nextEpisode(in refs: [ShortDramaEpisodeRef],
                     after current: ShortDramaEpisodeRef) -> ShortDramaEpisodeRef? {
        refs.first {
            $0.indexInLine > current.indexInLine
                && !failedEpisodeKeys.contains($0.key)
        }
    }
}

// MARK: 下一条预取计划（纯逻辑）

enum ShortDramaNetworkClass: Equatable {
    case wifi
    case cellular
    case lowData
    case unknown
}

struct ShortDramaPrefetchPlan: Equatable {
    /// 提前拉详情（拿集列表）的条目下标。
    var detailIndices: [Int] = []
    /// 提前解析播放地址的条目下标（最贵，只给紧邻下一条）。
    var playResolveIndices: [Int] = []
    /// 提前拉海报的条目下标。
    var posterIndices: [Int] = []
}

enum ShortDramaPrefetchPlanner {
    /// 按网络档位定预取深度。蜂窝/低数据收紧（同首帧竞速的
    /// 蜂窝默认关预拉纪律）；已预取/已失败条目跳过不重复拉。
    static func plan(items: [ShortDramaItem],
                     currentIndex: Int,
                     prefetchedItemKeys: Set<String> = [],
                     failedItemKeys: Set<String> = [],
                     network: ShortDramaNetworkClass) -> ShortDramaPrefetchPlan {
        let depths: (detail: Int, play: Int, poster: Int)
        switch network {
        case .wifi: depths = (2, 1, 6)
        case .cellular, .unknown: depths = (1, 1, 3)
        case .lowData: depths = (0, 0, 1)
        }
        var plan = ShortDramaPrefetchPlan()
        guard currentIndex >= 0, !items.isEmpty else { return plan }
        var index = currentIndex + 1
        while index < items.count {
            let item = items[index]
            let offset = plan.posterIndices.count
            if offset < depths.poster {
                plan.posterIndices.append(index)
            }
            let skipFetch = prefetchedItemKeys.contains(item.dedupKey)
                || failedItemKeys.contains(item.dedupKey)
            if !skipFetch {
                if plan.detailIndices.count < depths.detail {
                    plan.detailIndices.append(index)
                }
                if plan.playResolveIndices.count < depths.play {
                    plan.playResolveIndices.append(index)
                }
            }
            if plan.posterIndices.count >= depths.poster,
               plan.detailIndices.count >= depths.detail,
               plan.playResolveIndices.count >= depths.play {
                break
            }
            index += 1
        }
        return plan
    }
}

// MARK: 缓存策略（纯逻辑，落盘走既有 LocalCache）

/// Feed 快照：线C 用 LocalCache 存取（namespace 建议 "short-drama"，
/// key 用 sourceSetFingerprint），本文件只定形态与新鲜度判定。
/// 快照只含条目元数据与源 id，不含源地址/凭证/直链。
struct ShortDramaFeedSnapshot: Codable, Equatable {
    var items: [ShortDramaItem]
    var summary: ShortDramaFeedSummary
    var storedAt: Date
    var sourceSetFingerprint: String
    /// 快照对应首批之后的分页偏移（秒开后 loadMore 从这里续拉，
    /// 不重召回首批源）。
    var nextOffset: Int = 0
}

enum ShortDramaCacheDecision: Equatable {
    case fresh
    /// 过软 TTL 但在可用窗内：先渲染快照，后台静默刷新（SWR）。
    case stale
    case miss
}

struct ShortDramaCachePolicy: Equatable {
    var freshTTL: TimeInterval = 30 * 60
    var staleTTL: TimeInterval = 6 * 60 * 60

    func decision(snapshot: ShortDramaFeedSnapshot?,
                  now: Date,
                  sourceSetFingerprint: String) -> ShortDramaCacheDecision {
        guard let snapshot,
              snapshot.sourceSetFingerprint == sourceSetFingerprint,
              !snapshot.items.isEmpty else { return .miss }
        // 封面几乎全缺的快照视为坏快照（域名策略误杀期烘焙的 nil
        // 封面会 fresh 30 分钟不自愈，剧场全占位）：强制重召回。
        if snapshot.items.count >= 20 {
            let withPoster = snapshot.items.filter {
                !($0.posterURL ?? "").isEmpty
            }.count
            if withPoster * 10 < snapshot.items.count { return .miss }
        }
        let age = now.timeIntervalSince(snapshot.storedAt)
        if age < 0 { return .miss }
        if age <= freshTTL { return .fresh }
        if age <= staleTTL { return .stale }
        return .miss
    }
}

// MARK: 加载速度策略（纯逻辑，2026-12-23 线C）
//
// 基线（实测，见 docs/subsystems/短剧.md）：首批 8 源约 15 秒出
// 247 条、供给偶发整源 25 秒超时、插件源首帧 1.0–4.4 秒、普通源
// 首帧约 2.6 秒。根因不在单请求慢，而在「等满整批才出流」：
// 首批并行召回却以最慢源为出流时刻，单源内 home→分类→专题串行。
// 对标成熟短剧 Feed 的秒开做法（只借鉴交互/信息架构）：快照先出、
// 够量即出、慢的后补、下一条/下一集提前备好。本策略只定阈值与
// 判定，执行在 ShortDramaAggregator.aggregateEarly 与
// ShortDramaLiveProvider；不降画质、不动强制硬解。
struct ShortDramaSpeedPolicy: Equatable {
    /// 首批够量条目数：达到即出流，不等其余慢源（慢源后补）。
    /// 首屏只需个位数条目起播，30 条足够滑一阵子等后补/分页。
    var enoughItemCount: Int = 30
    /// 插件源条目够量数：插件源是用户预期主供给（2026-12-23
    /// 纠正），插件条目达到此数即可出流，哪怕普通源还没回。
    var enoughPluginItemCount: Int = 12
    /// 首批软截止（秒）：到点已有条目就出流（哪怕未够量、
    /// 插件源未回），避免为等插件把首屏拖回十几秒；
    /// 未回的源转后补，不丢弃。
    var firstBatchSoftDeadlineSeconds: Double = 6
    /// 首批单源硬超时（秒）：首批只等快源，超时源转后补以
    /// 完整超时重试。后续批次/后补用聚合器默认 25 秒。
    var firstBatchPerSourceTimeoutSeconds: Double = 10
    /// 单源内够量跳过阈值：home/分类已召回达到此数，跳过
    /// 其余分类/专题串行拉取（插件源整源超时的已实测防线）。
    var perSourceEnoughCount: Int = 30

    /// 首批是否可以提前出流。判定顺序：
    /// 1. 全部源已回 → 出流（无可等）。
    /// 2. 插件条目够量 → 出流（主供给已到）。
    /// 3. 总条目够量且（无插件源在批内，或已有插件条目，
    ///    或已过软截止）→ 出流。插件源在批内但一条未回且
    ///    未过软截止时不出流：普通源抢先出流会让首屏落普通源，
    ///    与用户「装了插件源 Feed 以它为主」的预期相悖。
    /// 4. 已过软截止且已有任意条目 → 出流，慢源后补。
    /// 无条目时永不提前出流（等到全部回/硬超时，避免空 Feed
    /// 误判无供给）。
    func shouldEmitEarly(itemCount: Int,
                         pluginItemCount: Int,
                         hasPluginSourceInBatch: Bool,
                         completedSources: Int,
                         totalSources: Int,
                         elapsedSeconds: Double) -> Bool {
        if completedSources >= totalSources { return true }
        guard itemCount > 0 else { return false }
        if pluginItemCount >= enoughPluginItemCount { return true }
        let pastSoftDeadline = elapsedSeconds >= firstBatchSoftDeadlineSeconds
        if itemCount >= enoughItemCount,
           !hasPluginSourceInBatch || pluginItemCount > 0 || pastSoftDeadline {
            return true
        }
        return pastSoftDeadline
    }
}
