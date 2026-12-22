import Foundation

// MARK: - 跨源收藏 / 聚合搜索治理（纯逻辑层）
//
// 改造清单 P0 第 2、3 项的独立实现：只依赖 Foundation 与 Models 值类型，
// 不引用 SwiftUI / AppStore / 引擎，视图层（FavoritesView / SearchView）
// 后续接线时消费这里的决策结果，本文件不触碰任何现有文件域。
//
// 现状核查（2026-12-22，基线 dcc88f5）：
// - FavoriteRecord 已含 sourceId + sourceName 快照 + createdAt，收藏页已是
// 跨源合并列表；缺：按源筛选、失效源兜底、点击自动切源的显式决策。
// - 聚合搜索已并发 + 单源超时 + 按源分组 + 代际戳防串；缺：同名多源聚合
// 去重、失败与无结果分开计数、部分失败明示、健康排序且后到不打乱顺序。

// MARK: 片名归一化

enum TitleNormalizer {
/// 聚合去重键：全角转半角、去空白与常见标点、拉丁字母小写。
/// 保留季/部等语义字（「第一季」与「第二季」不合并），只去装饰性差异。
static func normalize(_ title: String) -> String {
var scalars: [UnicodeScalar] = []
for scalar in title.unicodeScalars {
var value = scalar.value
// 全角 ASCII（！-～）转半角，全角空格转普通空格后统一剔除。
if (0xFF01...0xFF5E).contains(value) { value -= 0xFEE0}
if value == 0x3000 { continue}
guard let converted = UnicodeScalar(value) else { continue}
if CharacterSet.whitespacesAndNewlines.contains(converted) { continue}
if Self.decorativePunctuation.contains(converted) { continue}
scalars.append(converted)
}
return String(String.UnicodeScalarView(scalars)).lowercased()
}

private static let decorativePunctuation: CharacterSet = {
var set = CharacterSet(charactersIn: "·・:：-—_~～|/\\()（）[]《》〈〉\"'“”‘’.,，。!！?？")
return set
}()

/// 年份键：只取首个 4 位数字年份，无年份返回空串（与有年份条目不误合并
/// 的取舍见 AggregateSearchGovernor.merge 的 yearless 归并规则）。
static func yearKey(_ year: String?) -> String {
guard let year else { return ""}
var digits = ""
for ch in year {
if ch.isNumber {
digits.append(ch)
if digits.count == 4 { return digits}
} else if !digits.isEmpty {
digits = ""
}
}
return ""
}
}

// MARK: 源健康分（聚合排序用，只消费真实搜索结果，不额外探测）

struct SourceHealth: Equatable {
var successes: Int = 0
var failures: Int = 0
var totalLatencySeconds: Double = 0

/// 0...1：成功率为主，平均延迟做次级惩罚（>8s 视为满惩罚）。
var score: Double {
let attempts = successes + failures
guard attempts > 0 else { return 0.5} // 无数据中性，不排头也不垫底
let rate = Double(successes) / Double(attempts)
let avg = successes > 0 ? totalLatencySeconds / Double(successes) : 8
let latencyPenalty = min(max(avg / 8, 0), 1) * 0.2
return min(max(rate - latencyPenalty, 0), 1)
}

mutating func record(success: Bool, latencySeconds: Double = 0) {
if success {
successes += 1
totalLatencySeconds += max(latencySeconds, 0)
} else {
failures += 1
}
}
}

// MARK: 聚合搜索治理

/// 单源一轮搜索的结果分类：失败与无结果必须分开，禁止合并成「无响应」。
enum SourceSearchOutcome {
case hits([MediaItem])
case empty
case failed(String)
}

struct SourceSearchBatch {
var sourceId: UUID
var sourceName: String
var outcome: SourceSearchOutcome
/// 源在配置中的原始顺序（order），健康分相同时的稳定次序。
var sourceOrder: Int
}

/// 同名多源聚合卡：一条卡保留全部源入口，点击后由用户选源或走健康最优源。
struct AggregatedSearchCard: Identifiable {
var id: String { dedupKey}
var dedupKey: String
var title: String
var year: String?
var posterURL: String?
var entries: [Entry]
/// 首次出现序号：慢源后到只追加入口，不打乱已展示卡片顺序。
var firstSeenIndex: Int

struct Entry: Identifiable {
var id: String { "\(sourceId.uuidString)|\(item.id)"}
var sourceId: UUID
var sourceName: String
var item: MediaItem
var healthScore: Double
var sourceOrder: Int
}

/// 默认打开入口：健康分最高，平局取配置顺序靠前。
var preferredEntry: Entry? {
entries.max { a, b in
if a.healthScore != b.healthScore { return a.healthScore < b.healthScore}
return a.sourceOrder > b.sourceOrder
}
}
}

struct AggregateSearchSummary: Equatable {
var totalSources: Int
var hitSources: Int
var emptySources: Int
var failedSources: Int
var cardCount: Int

/// 部分失败明示文案；全部失败才算真失败，全部无结果是真空态。
var userNotice: String? {
if totalSources == 0 { return "没有可搜索的源。"}
if failedSources == totalSources { return "全部 \(totalSources) 个源无响应，请检查网络或源配置。"}
if failedSources > 0 { return "\(failedSources) 个源无响应，其余结果如下。"}
return nil
}

var isTrueEmpty : Bool { cardCount == 0 && failedSources == 0 && totalSources > 0}
}

enum AggregateSearchGovernor {
/// 把逐源结果合并为聚合卡。
/// - 去重键 = 归一化片名 + 年份；无年份条目归并进同名唯一有年份卡，
/// 同名存在多个年份时无年份条目自成一卡，避免串到错的年份。
/// - 同源同条目（item.id 相同）只保留一份；同源同名不同 id 保留多入口。
/// - 卡片顺序 = 首次出现顺序（调用方按到达顺序喂入即渐进稳定）；
/// 卡内入口按健康分降序、配置顺序升序。
static func merge(batches: [SourceSearchBatch],
health: [UUID: SourceHealth] = [:])
-> (cards: [AggregatedSearchCard], summary: AggregateSearchSummary) {
var cardsByKey: [String: AggregatedSearchCard] = [:]
var keyOrder: [String] = []
var seenEntries: Set<String> = []
var hit = 0, empty = 0, failed = 0

// 预扫：同名有年份集合，决定无年份条目的归并去向。
var yearsByTitle: [String: Set<String>] = [:]
for batch in batches {
guard case .hits(let items) = batch.outcome else { continue}
for item in items {
let y = TitleNormalizer.yearKey(item.year)
if !y.isEmpty {
yearsByTitle[TitleNormalizer.normalize(item.title), default: []].insert(y)
}
}
}

func dedupKey(for item: MediaItem) -> String {
let title = TitleNormalizer.normalize(item.title)
let year = TitleNormalizer.yearKey(item.year)
if !year.isEmpty { return "\(title)|\(year)"}
if let years = yearsByTitle[title], years.count == 1, let only = years.first {
return "\(title)|\(only)"
}
return "\(title)|"
}

for batch in batches {
switch batch.outcome {
case .empty: empty += 1
case .failed: failed += 1
case .hits(let items):
if items.isEmpty { empty += 1; break}
hit += 1
let score = health[batch.sourceId]?.score ?? 0.5
for item in items {
let entryId = "\(batch.sourceId.uuidString)|\(item.id)"
if seenEntries.contains(entryId) { continue}
seenEntries.insert(entryId)
let key = dedupKey(for: item)
let entry = AggregatedSearchCard.Entry(
sourceId: batch.sourceId, sourceName: batch.sourceName,
item: item, healthScore: score, sourceOrder: batch.sourceOrder)
if var card = cardsByKey[key] {
card.entries.append(entry)
if card.posterURL == nil { card.posterURL = item.posterURL}
if card.year == nil { card.year = item.year}
cardsByKey[key] = card
} else {
cardsByKey[key] = AggregatedSearchCard(
dedupKey: key, title: item.title, year: item.year,
posterURL: item.posterURL, entries: [entry],
firstSeenIndex: keyOrder.count)
keyOrder.append(key)
}
}
}
}

let cards = keyOrder.compactMap { key -> AggregatedSearchCard? in
guard var card = cardsByKey[key] else { return nil}
card.entries.sort {
if $0.healthScore != $1.healthScore { return $0.healthScore > $1.healthScore}
return $0.sourceOrder < $1.sourceOrder
}
return card
}
let summary = AggregateSearchSummary(
totalSources : batches.count, hitSources: hit,
emptySources: empty, failedSources: failed, cardCount: cards.count)
return (cards, summary)
}

/// 增量合并的卡序稳定化：已展示卡保持原相对顺序（慢源后到、翻页追加
/// 只给已有卡追加入口或在尾部新增卡），已消失的卡（源被删/停用）剔除。
/// 视图每批到达时 merge 全量重算后过一遍本函数，previousOrder 传上批
/// 展示的 dedupKey 顺序；首批传空数组即按 merge 的首次出现序。
static func stabilize(cards: [AggregatedSearchCard],
previousOrder: [String]) -> [AggregatedSearchCard] {
guard !previousOrder.isEmpty else { return cards }
let rank = Dictionary(previousOrder.enumerated().map { ($0.element, $0.offset) },
uniquingKeysWith: { first, _ in first })
return cards.enumerated().sorted { a, b in
let ra = rank[a.element.dedupKey]
let rb = rank[b.element.dedupKey]
switch (ra, rb) {
case let (x?, y?): return x < y
case (_?, nil): return true
case (nil, _?): return false
case (nil, nil): return a.offset < b.offset
}
}.map(\.element)
}
}

// MARK: 跨源收藏 / 历史治理

/// 点击跨源条目的决策：视图层只执行，不自行判断。
enum CrossSourceOpenDecision: Equatable {
/// 源仍在：打开详情；needsSwitch 表示与当前源不同，打开前先切源，
/// 保证详情/播放/历史续播都落在条目所属源。
case open(sourceId: UUID, needsSwitch: Bool)
/// 源已删除/停用：不进死详情，给「在其他源找同名」兜底搜索。
case orphanFallback(keyword: String, sourceName: String)
}

struct SourceFacet: Identifiable, Equatable {
var id: String { sourceId?.uuidString ?? "orphan"}
/// nil = 已失效源的集合面。
var sourceId: UUID?
var sourceName: String
var count: Int
}

enum CrossSourceLibrary {
/// 收藏合并视图：按加入时间倒序（createdAt），同刻保持原序稳定。
static func mergedFavorites(_ favorites: [FavoriteRecord],
filterSourceId: UUID?? = nil) -> [FavoriteRecord] {
let filtered: [FavoriteRecord]
if let filter = filterSourceId {
filtered = favorites.filter { $0.sourceId == filter}
} else {
filtered = favorites
}
return filtered.enumerated()
.sorted {
if $0.element.createdAt != $1.element.createdAt {
return $0.element.createdAt > $1.element.createdAt
}
return $0.offset < $1.offset
}
.map(\.element)
}

/// 历史合并视图：按最近观看倒序。
static func mergedHistory(_ history: [HistoryRecord],
filterSourceId: UUID?? = nil) -> [HistoryRecord] {
let filtered: [HistoryRecord]
if let filter = filterSourceId {
filtered = history.filter { $0.sourceId == filter}
} else {
filtered = history
}
return filtered.enumerated()
.sorted {
if $0.element.updatedAt != $1.element.updatedAt {
return $0.element.updatedAt > $1.element.updatedAt
}
return $0.offset < $1.offset
}
.map(\.element)
}

/// 按源筛选面：现存源按条数降序，失效源合并为一个「已删除的源」面置尾。
/// existingSourceIds 为当前配置中启用且引擎可用的源 id 集合。
static func favoriteFacets(_ favorites: [FavoriteRecord],
existingSourceIds: Set<UUID>) -> [SourceFacet] {
facets(pairs: favorites.map { ($0.sourceId, $0.sourceName)},
existingSourceIds: existingSourceIds)
}

static func historyFacets(_ history: [HistoryRecord],
existingSourceIds: Set<UUID>) -> [SourceFacet] {
facets(pairs: history.map { ($0.sourceId, $0.sourceName)},
existingSourceIds: existingSourceIds)
}

private static func facets(pairs: [(UUID, String)],
existingSourceIds: Set<UUID>) -> [SourceFacet] {
var counts: [UUID: (name: String, count: Int)] = [:]
var orphanCount = 0
for (id, name) in pairs {
if existingSourceIds.contains(id) {
counts[id, default: (name, 0)].count += 1
} else {
orphanCount += 1
}
}
var result = counts
.map { SourceFacet(sourceId: $0.key, sourceName: $0.value.name, count: $0.value.count)}
.sorted {
if $0.count != $1.count { return $0.count > $1.count}
return $0.sourceName < $1.sourceName
}
if orphanCount > 0 {
result.append(SourceFacet(sourceId: nil, sourceName: "已删除的源", count: orphanCount))
}
return result
}

/// 收藏点击决策。currentSourceId 为当前激活源（可空）。
static func openDecision(for record: FavoriteRecord,
existingSourceIds: Set<UUID>,
currentSourceId: UUID?) -> CrossSourceOpenDecision {
decision(sourceId: record.sourceId, sourceName: record.sourceName,
title: record.item.title,
existingSourceIds: existingSourceIds, currentSourceId: currentSourceId)
}

/// 历史点击决策（与收藏同一规则，进度恢复由详情页按所属源读取）。
static func openDecision(for record: HistoryRecord,
existingSourceIds: Set<UUID>,
currentSourceId: UUID?) -> CrossSourceOpenDecision {
decision(sourceId: record.sourceId, sourceName: record.sourceName,
title: record.item.title,
existingSourceIds: existingSourceIds, currentSourceId: currentSourceId)
}

private static func decision(sourceId: UUID, sourceName: String, title: String,
existingSourceIds: Set<UUID>,
currentSourceId: UUID?) -> CrossSourceOpenDecision {
guard existingSourceIds.contains(sourceId) else {
return .orphanFallback(keyword: title, sourceName: sourceName)
}
return .open(sourceId: sourceId, needsSwitch: currentSourceId != sourceId)
}

/// 同名跨源收藏分组：同一部剧在多个源各收藏一份时，合并视图可折叠展示。
/// 返回归一化片名 -> 记录组（仅含 ≥2 条的组），组内按加入时间倒序。
static func duplicateFavoriteGroups(_ favorites: [FavoriteRecord]) -> [String: [FavoriteRecord]] {
var groups: [String: [FavoriteRecord]] = [:]
for record in mergedFavorites(favorites) {
let key = TitleNormalizer.normalize(record.item.title)
+ "|" + TitleNormalizer.yearKey(record.item.year)
groups[key, default: []].append(record)
}
return groups.filter { $0.value.count >= 2}
}
}
