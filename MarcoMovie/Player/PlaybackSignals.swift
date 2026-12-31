import Foundation

/// 出画信号判定（纯逻辑，单测覆盖）。
///
/// 两档信号严格分离（#5 黑屏假在播根因）：
/// - 严格出画（加载浮层/看门狗）：只认表面真出画——AV 层
///   isReadyForDisplay、mpv PLAYBACK_RESTART+表面挂载合成的
///   hasFirstFrame。引擎状态（isPlaying/duration/restart 已发但
///   表面未挂）绝不冒充出画，黑屏时浮层必须如实显示加载。
/// - 放宽可用（全屏按钮 canExpand）：严格出画或任一在播证据
///   （引擎首帧/restart/isPlaying/duration 已知）即启用，避免
///   单一信号漏发把用户困在小窗（真机全屏钮永禁用 bug）。
enum PlaybackSignals {
    /// 严格出画：浮层与看门狗只认这个。
    static func surfaceFrameReady(kind: PlayerEngineKind,
                                  layerReady: Bool,
                                  engineFirstFrame: Bool) -> Bool {
        switch kind {
        case .avPlayer:
            // AV 只认本层 isReadyForDisplay；引擎 hasFirstFrame 是
            // item ready+playing 状态，层未挂载/被移交时画面仍黑。
            return layerReady
        case .mpv:
            // mpv 的 hasFirstFrame 本身即首帧+表面挂载的合成信号。
            return engineFirstFrame
        }
    }

    /// 全屏按钮可用：出错放行（全屏有重试/切引擎卡）；其余任一
    /// 出画/在播证据成立即启用，只放宽按钮、不放宽浮层。
    static func canExpand(hasError: Bool,
                          surfaceReady: Bool,
                          engineEvidence: Bool,
                          isPlaying: Bool,
                          duration: Double) -> Bool {
        if hasError { return true }
        return surfaceReady || engineEvidence || isPlaying || duration > 0
    }

    /// 全屏看门狗裁决：首帧已出/用户已暂停（无播放意图）不动作；
    /// 到预算时允许自动切引擎则切，否则（自动兜底后的第二引擎）
    /// 必须超时报错，绝不无限转圈。
    enum WatchdogAction: Equatable {
        case wait
        case switchEngine
        case timeoutError
    }

    /// 有加载速度（>10KB/s 字节进展）绝不判超时/切引擎（用户
    /// 2026-12-27 明确要求）：大文件首帧前持续下载是健康状态，
    /// 绝对时长预算会把 9.7GB 夸克原画在出画前误杀。计时只认
    /// 连续无进展时长 continuousNoProgress（有进展即清零）；
    /// 未传时退回旧 waited 口径兼容既有调用/测试。
    static let progressSpeedThreshold: Double = 10 * 1024

    static func watchdogAction(waited: Double,
                               budget: Double,
                               allowAutoSwitch: Bool,
                               hasFirstFrame: Bool,
                               wantsToPlay: Bool,
                               otherEngineKnownFailed: Bool = false,
                               continuousNoProgress: Double? = nil,
                               downloadSpeed: Double = 0) -> WatchdogAction {
        if hasFirstFrame || !wantsToPlay { return .wait }
        if downloadSpeed > progressSpeedThreshold { return .wait }
        let effectiveWaited = continuousNoProgress ?? waited
        guard effectiveWaited >= budget else { return .wait }
        return (allowAutoSwitch && !otherEngineKnownFailed) ? .switchEngine : .timeoutError
    }

    /// 首帧看门狗预算（秒）：
    /// - AVPlayer 在首个分片或尾部 moov（约 2.4MB）下完前 accessLog 为空（downloadSpeed=0），
    ///   给无进展 12s、有进展/下载中 14s、高速下载 15s，避免慢代理 4K MP4 在 9~11s 出画前被误杀；
    ///   死链（502/404）2s 内即刻报错，HEVC-TS 有声无画 1.5s 即刻切 mpv，均不受此上限拖累。
    /// - mpv 无进展 10s 立刻切 AVPlayer，已加载文件/有缓冲进展给 18s。
    static func firstFrameBudget(kind: PlayerEngineKind,
                                 noProgress: Bool,
                                 downloadSpeed: Double) -> Double {
        switch kind {
        case .mpv:
            return noProgress ? 7 : 18
        case .avPlayer:
            if downloadSpeed > 256 * 1024 { return 15 }
            if downloadSpeed > 64 * 1024 || !noProgress { return 14 }
            return 8
        }
    }

    /// 旧引擎续播切引擎：新引擎在后台暂停加载的就绪判定。
    /// AV 暂停态 hasFirstFrame 不会置位（只在 ready+playing 时），
    /// 以 duration+分辨率已知（item ready）为准；mpv 表面挂在旧
    /// 表面之下，以合成首帧或 restart+duration 为准。
    static func pendingEngineReady(kind: PlayerEngineKind,
                                   hasFirstFrame: Bool,
                                   hasPlaybackRestarted: Bool,
                                   duration: Double,
                                   videoWidth: Double,
                                   videoHeight: Double) -> Bool {
        switch kind {
        case .avPlayer:
            return hasFirstFrame
                || (duration > 0 && videoWidth > 0 && videoHeight > 0)
        case .mpv:
            return hasFirstFrame
                || (hasPlaybackRestarted && duration > 0)
        }
    }

    /// 是否进入下一集末尾真预缓冲窗口（剩余 ≤ 120s，首帧加速提前，含片尾跳过点；短视频 < 40s 播过半即触发）。
    static func shouldPrebufferNextEpisode(currentTime: Double,
                                           duration: Double,
                                           outroStart: Double) -> Bool {
        let effectiveEnd: Double
        if outroStart > 0 && (duration <= 0 || outroStart < duration) {
            effectiveEnd = outroStart
        } else {
            effectiveEnd = duration
        }
        guard effectiveEnd > 10, currentTime > 0 else { return false }
        let remaining = effectiveEnd - currentTime
        let window = effectiveEnd < 40 ? min(effectiveEnd * 0.5, 15) : 120
        return remaining > 0 && remaining <= window
    }
}

/// 最新令牌门：多任务竞态时只有最后一次发起的任务可提交结果，
/// 先发起后完成的旧任务（预缓冲劫持会话根因）一律丢弃。
final class LatestTokenGate {
    private(set) var current = 0

    func begin() -> Int {
        current += 1
        return current
    }

    func isCurrent(_ token: Int) -> Bool {
        token == current && token != 0
    }

    func invalidate() {
        current += 1
    }
}

/// 死线自动顺延换线策略（纯逻辑，单测覆盖）：
/// 当前线路双引擎均确认失败且未出首帧时，顺延尝试后续可用线路（单次点播最多自动跳 2 条），
/// 既能无感绕开 502/407 上游死线，也能在整体断网时快速止损而不无限循环。
/// 播放解析错误文案人话化（纯逻辑，单测覆盖）：spider 原始
/// msg 如「[quark](save) 夸克接口异常：HTTP 404」用户看不懂，
/// 按可判定语义翻译；无法判定的原样透传不臆造。
enum PlayErrorText {
    static func friendly(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("quark") || raw.contains("夸克") {
            if raw.contains("404") {
                return "夸克分享已失效或被删除（转存接口返回 404）。可换一条线路，或换源再试。"
            }
            if raw.contains("401") || raw.contains("403") {
                return "夸克登录状态可能已失效（接口返回 \(raw.contains("401") ? "401" : "403")）。可重新扫码登录夸克后再试。"
            }
        }
        if raw.contains("detail 返回空") || raw.contains("返回空 list")
            || raw.contains("详情没有返回") {
            return "这条内容在当前源里找不到了，可能已下架或链接已过期。可以继续播放上次的进度，或换个源再试。"
        }
        if raw.contains("play 返回空") || raw.contains("返回空 url") {
            return "当前线路没有给出可播放的地址，可能已失效。可以换一条线路，或换个源再试。"
        }
        // 「结果为空：<spider 原文>」不把内部说法露给用户。
        for prefix in ["结果为空：", "结果为空:"] where raw.hasPrefix(prefix) {
            let rest = String(raw.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || rest.lowercased().contains("csp")
                || rest.lowercased().contains("list")
                || rest.lowercased().contains("url") {
                return "这条内容在当前源里找不到了，可能已下架或链接已过期。可以继续播放上次的进度，或换个源再试。"
            }
            return friendly(rest)
        }
        return raw
    }
}

/// 详情加载失败时的备选源匹配（纯逻辑，单测覆盖）：当前源详情
/// 返回空（分享失效/id 过期/下架）时，按片名在其他启用源里找
/// 同名同年条目，给可用换源入口，不停死在错误卡。
enum DetailFallbackPolicy {
    static let maxCandidateSources = 12
    static let maxCandidates = 6

    static func normalizedTitle(_ title: String) -> String {
        title.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    /// 同名（归一后相等）且年份不冲突才算同一条；年份任一缺失放行，
    /// 两边都有年份且不同拒绝（同名不同年多为翻拍/续作）。
    static func isMatch(candidate: MediaItem, target: MediaItem) -> Bool {
        let a = normalizedTitle(candidate.title)
        let b = normalizedTitle(target.title)
        guard !a.isEmpty, a == b else { return false }
        let yearA = candidate.year?.filter(\.isNumber) ?? ""
        let yearB = target.year?.filter(\.isNumber) ?? ""
        if yearA.count >= 4, yearB.count >= 4 {
            return String(yearA.prefix(4)) == String(yearB.prefix(4))
        }
        return true
    }

    static func candidateSources(from sources: [SourceConfig],
                                 excluding currentId: UUID) -> [SourceConfig] {
        sources
            .filter { $0.id != currentId && $0.enabled && $0.isEngineReady
                && $0.searchable != false }
            .sorted { $0.order < $1.order }
            .prefix(maxCandidateSources)
            .map { $0 }
    }
}

enum LineFailoverPolicy {
    static let maxAutoSwitches = 2

    /// 在目标线路中查找与当前集对应的剧集：精确集名优先，其次按集序号（0-based）兜底，最后落首集。
    static func matchingEpisode(in line: PlayLine,
                                episodeTitle: String,
                                episodeIndex: Int?) -> PlayEpisode? {
        if let exact = line.episodes.first(where: { $0.title == episodeTitle }) {
            return exact
        }
        if let episodeIndex, line.episodes.indices.contains(episodeIndex) {
            return line.episodes[episodeIndex]
        }
        return line.episodes.first
    }

    static func nextCandidate(lines: [PlayLine],
                              currentLineIndex: Int,
                              episodeTitle: String,
                              episodeIndex: Int?,
                              triedLineNames: Set<String>,
                              switchesSoFar: Int) -> (lineIndex: Int, line: PlayLine, episode: PlayEpisode)? {
        guard switchesSoFar < maxAutoSwitches, lines.count > 1 else { return nil }
        let safeCurrent = lines.indices.contains(currentLineIndex) ? currentLineIndex : 0
        for offset in 1..<lines.count {
            let idx = (safeCurrent + offset) % lines.count
            let line = lines[idx]
            if triedLineNames.contains(line.name) { continue }
            if let exact = line.episodes.first(where: { $0.title == episodeTitle }) {
                return (idx, line, exact)
            }
            if let episodeIndex, line.episodes.indices.contains(episodeIndex) {
                return (idx, line, line.episodes[episodeIndex])
            }
        }
        return nil
    }
}
