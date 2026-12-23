import Foundation

// MARK: - 短剧供给审计探针（只读统计，不碰凭证）
//
// 用途：主线在模拟器（已导入五配置 + 插件源的真实数据环境）跑一轮，
// 回答「短剧供给够不够撑一个 Tab」：条目量 / 集数分布 / 播放解析
// 成功率 / 更新频率。纪律：
// - 报告只含计数、分类名、引擎类型与匿名源序号；不含源地址、
//   ticket、cookie、直链、条目标题（redactedLines 可直接贴报告）。
// - 竖屏比在数据层测不到（PlayResult 无尺寸），必须由播放层拿到
//   VideoStreamInfo 真实像素后回填 AspectSample 再汇总；探针本身
//   不声称竖屏数字。
// - 更新频率需两次间隔运行的快照对比（compareSnapshots），单次
//   运行只能给条目量，禁止由单次数据推断更新频率。

struct ShortDramaProbeConfig: Equatable {
    /// 每源抽样实测播放解析的条目数上限（0 = 不测播放，只测供给）。
    var playSamplesPerSource: Int = 2
    /// 单次 detail/play 解析超时（秒）。
    var playTimeoutSeconds: Double = 20
    var aggregator: ShortDramaAggregatorConfig = ShortDramaAggregatorConfig()

    init() {}
}

/// 单源审计行（匿名：只用序号 + 引擎类型标识，不用源名/地址）。
struct ShortDramaProbeSourceRow: Codable, Equatable {
    var index: Int
    var kind: SourceKind
    var outcome: String // hits / empty / failed
    var metrics: ShortDramaSourceMetrics
    var detailSampled: Int = 0
    var detailSucceeded: Int = 0
    var playSampled: Int = 0
    var playSucceeded: Int = 0
    /// 解析成功结果的格式分布（如 m3u8/mp4/unknown），不含地址。
    var playFormats: [String: Int] = [:]
    /// 抽样条目的集数（详情首选线路集数），无详情成功时为空。
    var sampledEpisodeCounts: [Int] = []
}

struct ShortDramaProbeReport: Codable, Equatable {
    var generatedAt: Date
    var sourceSetFingerprint: String
    var summary: ShortDramaFeedSummary
    var rows: [ShortDramaProbeSourceRow]
    /// 合并后条目的集数分布（remarks 解析值，未知集数不计入）。
    var episodeCountKnown: Int = 0
    var episodeCountMedian: Int?
    var episodeCountAtLeast30: Int = 0
    var posterCoverage: Double = 0
    /// 播放层回填的真实像素样本汇总；探针自跑时为 nil（未测）。
    var aspect: ShortDramaAspectSummary?

    var playSampledTotal: Int { rows.reduce(0) { $0 + $1.playSampled } }
    var playSucceededTotal: Int { rows.reduce(0) { $0 + $1.playSucceeded } }
    /// 播放解析成功率；未抽样时 nil，不以 0 冒充测过。
    var playSuccessRate: Double? {
        guard playSampledTotal > 0 else { return nil }
        return Double(playSucceededTotal) / Double(playSampledTotal)
    }

    /// 可直接贴进报告的脱敏摘要行（计数与分类名，无地址/标题/凭证）。
    func redactedLines() -> [String] {
        var lines: [String] = []
        lines.append("源数 \(summary.totalSources)：命中 \(summary.hitSources)"
            + " / 无供给 \(summary.emptySources) / 失败 \(summary.failedSources)")
        lines.append("合并条目 \(summary.itemCount)"
            + "（confirmed \(summary.confirmedCount)"
            + " / candidate \(summary.candidateCount)）")
        if let median = episodeCountMedian {
            lines.append("集数已知 \(episodeCountKnown) 条，中位 \(median) 集，"
                + "≥30 集 \(episodeCountAtLeast30) 条")
        } else {
            lines.append("集数已知 0 条（remarks 无集数信息）")
        }
        lines.append(String(format: "海报覆盖率 %.0f%%", posterCoverage * 100))
        if let rate = playSuccessRate {
            lines.append(String(format: "播放解析抽样 %d 条，成功率 %.0f%%",
                                playSampledTotal, rate * 100))
        } else {
            lines.append("播放解析未抽样（playSamplesPerSource=0）")
        }
        if let aspect {
            lines.append(String(format: "竖屏样本 %d 条，竖屏比 %.0f%%",
                                aspect.sampleCount, aspect.portraitRatio * 100))
        } else {
            lines.append("竖屏比未测（需播放层回填真实像素尺寸）")
        }
        for row in rows {
            let matched = row.metrics.matchedCategoryNames.isEmpty
                ? "-" : row.metrics.matchedCategoryNames.joined(separator: "/")
            lines.append("源#\(row.index) \(row.kind.rawValue) \(row.outcome)"
                + " 分类\(row.metrics.categoriesTotal) 命中类[\(matched)]"
                + " 专题\(row.metrics.topicsTotal)/命中\(row.metrics.matchedTopicCount)"
                + " 扫\(row.metrics.scannedItems) 留\(row.metrics.keptItems)"
                + " (C\(row.metrics.confirmedItems)/c\(row.metrics.candidateItems))"
                + (row.metrics.searchFallbackUsed ? " 搜索兜底" : "")
                + " 子失败\(row.metrics.partialFailures)"
                + String(format: " %.1fs", row.metrics.latencySeconds)
                + " 播放抽样\(row.playSucceeded)/\(row.playSampled)")
        }
        return lines
    }
}

/// 播放层回填的真实像素尺寸样本汇总（竖屏比唯一可信来源）。
struct ShortDramaAspectSample: Codable, Equatable {
    var width: Int
    var height: Int
    var isPortrait: Bool { height > width }
}

struct ShortDramaAspectSummary: Codable, Equatable {
    var sampleCount: Int
    var portraitCount: Int
    var portraitRatio: Double {
        sampleCount > 0 ? Double(portraitCount) / Double(sampleCount) : 0
    }

    static func summarize(_ samples: [ShortDramaAspectSample]) -> ShortDramaAspectSummary? {
        let valid = samples.filter { $0.width > 0 && $0.height > 0 }
        guard !valid.isEmpty else { return nil }
        return ShortDramaAspectSummary(
            sampleCount: valid.count,
            portraitCount: valid.filter(\.isPortrait).count)
    }
}

/// 两次快照对比（更新频率）：只比 dedupKey 集合，不比标题文本。
struct ShortDramaSupplyDelta: Equatable {
    var intervalHours: Double
    var newItems: Int
    var removedItems: Int
    var retainedItems: Int
    /// 每日新增条目估算；间隔太短（<1h）时为 nil，不放大噪声。
    var newItemsPerDay: Double? {
        guard intervalHours >= 1 else { return nil }
        return Double(newItems) / intervalHours * 24
    }
}

enum ShortDramaSupplyProbe {
    /// 跑一轮供给审计：聚合召回 + 可选播放解析抽样。
    /// 只读：不写 store、不改当前源、不落盘（报告由调用方处置）。
    static func run(sources: [SourceConfig],
                    provider: ShortDramaSourceProviding = EngineShortDramaProvider(),
                    config: ShortDramaProbeConfig = ShortDramaProbeConfig()) async
        -> ShortDramaProbeReport {
        let candidates = ShortDramaAggregator.candidateSources(from: sources)
        let result = await ShortDramaAggregator.aggregate(
            sources: candidates, provider: provider, config: config.aggregator)
        let sourceById = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })

        var rows: [ShortDramaProbeSourceRow] = []
        let sortedBatches = result.batches.sorted {
            ($0.sourceOrder, $0.sourceName) < ($1.sourceOrder, $1.sourceName)
        }
        for (offset, batch) in sortedBatches.enumerated() {
            var row = ShortDramaProbeSourceRow(
                index: offset + 1, kind: batch.sourceKind,
                outcome: outcomeName(batch.outcome), metrics: batch.metrics)
            if config.playSamplesPerSource > 0,
               case .hits(let hits) = batch.outcome,
               let source = sourceById[batch.sourceId] {
                await samplePlayback(source: source, hits: hits,
                                     provider: provider, config: config, row: &row)
            }
            rows.append(row)
        }

        let knownEpisodes = result.items.compactMap(\.episodeCount).sorted()
        var report = ShortDramaProbeReport(
            generatedAt: Date(),
            sourceSetFingerprint: ShortDramaAggregator
                .sourceSetFingerprint(for: candidates),
            summary: result.summary,
            rows: rows)
        report.episodeCountKnown = knownEpisodes.count
        report.episodeCountMedian = median(knownEpisodes)
        report.episodeCountAtLeast30 = knownEpisodes.filter { $0 >= 30 }.count
        report.posterCoverage = result.items.isEmpty ? 0
            : Double(result.items.filter { $0.posterURL != nil }.count)
                / Double(result.items.count)
        return report
    }

    /// 两次运行的更新频率对比（快照由调用方间隔保存后传入）。
    static func compareSnapshots(earlier: ShortDramaFeedSnapshot,
                                 later: ShortDramaFeedSnapshot) -> ShortDramaSupplyDelta {
        let earlierKeys = Set(earlier.items.map(\.dedupKey))
        let laterKeys = Set(later.items.map(\.dedupKey))
        return ShortDramaSupplyDelta(
            intervalHours: later.storedAt.timeIntervalSince(earlier.storedAt) / 3600,
            newItems: laterKeys.subtracting(earlierKeys).count,
            removedItems: earlierKeys.subtracting(laterKeys).count,
            retainedItems: earlierKeys.intersection(laterKeys).count)
    }

    static func median(_ sortedValues: [Int]) -> Int? {
        guard !sortedValues.isEmpty else { return nil }
        let mid = sortedValues.count / 2
        if sortedValues.count % 2 == 1 { return sortedValues[mid] }
        return (sortedValues[mid - 1] + sortedValues[mid]) / 2
    }

    private static func outcomeName(_ outcome: ShortDramaSourceOutcome) -> String {
        switch outcome {
        case .hits: return "hits"
        case .empty: return "empty"
        case .failed: return "failed"
        }
    }

    /// 抽样详情+首集播放解析：只记成功/失败与格式，不留地址。
    /// confirmed 优先抽样；单条失败不中断其余抽样。
    private static func samplePlayback(source: SourceConfig,
                                       hits: [ShortDramaCandidate],
                                       provider: ShortDramaSourceProviding,
                                       config: ShortDramaProbeConfig,
                                       row: inout ShortDramaProbeSourceRow) async {
        let ordered = hits.sorted {
            $0.classification.score > $1.classification.score
        }
        for candidate in ordered.prefix(max(0, config.playSamplesPerSource)) {
            row.detailSampled += 1
            let detail: MediaDetail
            do {
                detail = try await AsyncTimeout.run(seconds: config.playTimeoutSeconds) {
                    try await provider.detail(config: source, itemId: candidate.item.id)
                }
            } catch {
                continue
            }
            row.detailSucceeded += 1
            let refs = ShortDramaEpisodeRef.refs(sourceId: source.id, detail: detail)
            if !refs.isEmpty { row.sampledEpisodeCounts.append(refs.count) }
            guard let first = refs.first else { continue }
            row.playSampled += 1
            do {
                let result = try await AsyncTimeout.run(seconds: config.playTimeoutSeconds) {
                    try await provider.play(config: source, episode: first.episode)
                }
                if result.url.hasPrefix("http") {
                    row.playSucceeded += 1
                    row.playFormats[result.format ?? "unknown", default: 0] += 1
                }
            } catch {
                continue
            }
        }
    }
}
