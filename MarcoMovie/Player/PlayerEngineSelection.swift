import Foundation

/// 播放引擎种类。主力 AVPlayer + mpv，外加实验验证引擎 FSPlayer（FFmpeg 8.1.2 + Metal + VT 硬解）。
enum PlayerEngineKind: String, CaseIterable {
    case avPlayer
    case mpv
    case fsPlayer

    var displayName: String {
        switch self {
        case .avPlayer: return "AVPlayer"
        case .mpv: return "mpv"
        case .fsPlayer: return "FSPlayer"
        }
    }
}

/// 按格式自动选引擎。
///
/// AVPlayer 只可靠支持 HLS（m3u8）与 MP4/MOV 系封装；MKV/FLV/AVI/TS
/// 等封装或其中的非系统编码（HEVC 10bit、AC3/DTS 音轨、外挂字幕）
/// 交给 mpv。判定顺序：`PlayResult.format` 提示优先，其次 URL 路径
/// 后缀（忽略 query）；都判不出来时默认 AVPlayer（无后缀直链多为
/// HLS，AVPlayer 可嗅探；失败后用户可在播放页手动切 mpv/FSPlayer）。
enum PlayerEngineSelection {
    static var isMPVAvailable: Bool {
        #if MM_MPV_ENGINE
        return true
        #else
        return false
        #endif
    }

    static var isFSAvailable: Bool {
        #if MM_FS_ENGINE
        return true
        #else
        return false
        #endif
    }

    /// 当前构建可用的全部播放引擎（按循环切换顺序）。
    static var availableKinds: [PlayerEngineKind] {
        var kinds: [PlayerEngineKind] = [.avPlayer]
        if isMPVAvailable { kinds.append(.mpv) }
        if isFSAvailable { kinds.append(.fsPlayer) }
        return kinds
    }

    /// 自动兜底目标引擎（不改变现有 AVPlayer <-> mpv 基线；FSPlayer 失败回退 AVPlayer）。
    static func fallbackKind(from current: PlayerEngineKind) -> PlayerEngineKind {
        switch current {
        case .avPlayer:
            return isMPVAvailable ? .mpv : (isFSAvailable ? .fsPlayer : .avPlayer)
        case .mpv:
            return .avPlayer
        case .fsPlayer:
            return .avPlayer
        }
    }

    /// 手动轮换引擎（AVPlayer -> mpv -> FSPlayer -> AVPlayer）。
    static func nextManualKind(after current: PlayerEngineKind) -> PlayerEngineKind {
        let all = availableKinds
        guard all.count > 1, let idx = all.firstIndex(of: current) else { return current }
        return all[(idx + 1) % all.count]
    }

    /// 按片源兜底：AVPlayer 明确不支持的容器/编码时，mpv 与 FSPlayer
    /// 互为兜底，绝不把 mkv/REMUX 兜底到 AVPlayer 静默黑屏等看门狗。
    /// AV 可播/未知时保持原基线（AV<->mpv、FS->AV）。
    static func fallbackKind(from current: PlayerEngineKind,
                             for result: PlayResult,
                             streamInfo: VideoStreamInfo? = nil,
                             titleHint: String = "") -> PlayerEngineKind {
        if case .unsupported = avPlayerSupport(for: result, streamInfo: streamInfo,
                                               titleHint: titleHint) {
            switch current {
            case .avPlayer:
                return isMPVAvailable ? .mpv : (isFSAvailable ? .fsPlayer : .avPlayer)
            case .mpv:
                return isFSAvailable ? .fsPlayer : .mpv
            case .fsPlayer:
                return isMPVAvailable ? .mpv : .fsPlayer
            }
        }
        return fallbackKind(from: current)
    }

    /// AVPlayer 支持判定（纯逻辑，合成数据可测）。
    /// - supported：HLS/MP4 系且无已知不兼容编码线索；
    /// - unsupported：明确不兼容容器（mkv/flv/avi/ts/webm 等）或
    ///   TrueHD/DTS/Opus 等系统不解的音轨线索，选 AV 必黑屏/无声；
    /// - unknown：无格式线索（无后缀直链、chunk lease 未带 format）、
    ///   AV1/VP9/HDR Vivid 等取决于设备/封装的情形——不静默黑屏，
    ///   手动选 AV 时先提示并给一键切换，用户仍可坚持尝试。
    /// 线索来源：format 提示、URL/sourceURL 后缀、已探测的真实流规格
    /// （streamInfo）、标题/线路名（titleHint，如 REMUX/臻彩）。
    /// HEVC Main10、AC3/EAC3、MP4 内杜比视界系统可解，不误判不支持。
    enum AVPlayerSupport: Equatable {
        case supported
        case unsupported(reason: String)
        case unknown(reason: String)
    }

    static func avPlayerSupport(for result: PlayResult,
                                streamInfo: VideoStreamInfo? = nil,
                                titleHint: String = "") -> AVPlayerSupport {
        let format = (result.format ?? "").lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = URL(string: result.url)?.pathExtension.lowercased() ?? ""
        let sourceExt = result.sourceURL
            .flatMap { URL(string: $0)?.pathExtension.lowercased() } ?? ""
        let hint = titleHint.lowercased()
        let audio = (streamInfo?.audioCodec ?? "").lowercased()
        let video = (streamInfo?.videoCodec ?? "").lowercased()

        // 明确不兼容容器：format、直链后缀、原始入口后缀任一命中。
        let containerTokens = [format, ext, sourceExt]
        if containerTokens.contains(where: { mpvFormats.contains($0) })
            || format.contains("matroska") || format.contains("x-flv")
            || format.contains("x-msvideo") || format.contains("mp2t")
            || hint.contains(".mkv") || hint.contains("matroska") {
            let name = [format, ext, sourceExt].first { mpvFormats.contains($0) } ?? "mkv"
            return .unsupported(reason: "AVPlayer 不支持 \(name.uppercased()) 封装")
        }
        // REMUX 几乎必为 mkv + TrueHD/DTS，AV 选了必黑屏/无声。
        if hint.contains("remux") {
            return .unsupported(reason: "AVPlayer 不支持 REMUX（多为 MKV + TrueHD/DTS）")
        }
        // 系统不解的音频编码（真实流规格或标题线索）。
        if audio.contains("truehd") || audio.contains("dts") || audio.contains("opus")
            || audio.contains("flac") || audio.contains("vorbis")
            || hint.contains("truehd") || hint.contains("dts-hd") || hint.contains("dts:x")
            || hint.contains("dtsx") {
            return .unsupported(reason: "AVPlayer 不支持该音轨编码（TrueHD/DTS 等）")
        }
        // 取决于设备/封装：不武断判死，但手动选 AV 先提示。
        if video.contains("av1") || video.contains("vp9") || video.contains("vp09")
            || hint.contains("av1") || hint.contains("vp9") {
            return .unknown(reason: "AV1/VP9 仅部分设备可由 AVPlayer 硬解")
        }
        if streamInfo?.dynamicRange == .hdrVivid
            || hint.contains("vivid") || hint.contains("臻彩") {
            return .unknown(reason: "HDR Vivid（臻彩）AVPlayer 可能无法正确呈现")
        }
        let isHLS = format == "m3u8" || format == "hls" || format.contains("mpegurl")
            || ext == "m3u8" || sourceExt == "m3u8"
        if isHLS { return .supported }
        if avPlayerFormats.contains(format) || format.contains("mp4")
            || avPlayerFormats.contains(ext) || avPlayerFormats.contains(sourceExt) {
            return .supported
        }
        // chunk lease 未带 format：上游容器未知（网盘大文件多为 mkv），
        // 自动路由已走 mpv/FS，手动选 AV 必须先提示。
        if CloudRangeProxy.isChunkLeaseResult(result) {
            return .unknown(reason: "网盘文件容器未知（大文件多为 MKV），AVPlayer 可能黑屏")
        }
        return .unknown(reason: "容器/编码未知，AVPlayer 可能无法播放")
    }

    /// 手动切引擎决策（纯逻辑）：切到 AV 且不支持/未知时先提示，
    /// 给一键切换到建议引擎，不静默黑屏等看门狗。
    enum ManualSwitchDecision: Equatable {
        case allow
        case promptUnsupported(reason: String, suggested: PlayerEngineKind)
        case promptUnknown(reason: String, suggested: PlayerEngineKind)
    }

    static func manualSwitchDecision(to target: PlayerEngineKind,
                                     for result: PlayResult,
                                     streamInfo: VideoStreamInfo? = nil,
                                     titleHint: String = "") -> ManualSwitchDecision {
        guard target == .avPlayer else { return .allow }
        let suggested: PlayerEngineKind = isMPVAvailable ? .mpv
            : (isFSAvailable ? .fsPlayer : .avPlayer)
        guard suggested != .avPlayer else { return .allow }
        switch avPlayerSupport(for: result, streamInfo: streamInfo, titleHint: titleHint) {
        case .supported:
            return .allow
        case .unsupported(let reason):
            return .promptUnsupported(reason: reason, suggested: suggested)
        case .unknown(let reason):
            return .promptUnknown(reason: reason, suggested: suggested)
        }
    }

    /// AVPlayer 不支持、应走 mpv 的封装格式。
    private static let mpvFormats: Set<String> = [
        "mkv", "flv", "avi", "ts", "m2ts", "mts", "wmv", "asf",
        "rmvb", "rm", "webm", "mpg", "mpeg", "vob", "divx", "ogv",
        "f4v", "swf", "dat", "iso",
    ]

    /// AVPlayer 原生支持的格式（HLS/MP4 系），优先系统引擎拿
    /// PiP/AirPlay/后台音频与最低功耗硬解。
    private static let avPlayerFormats: Set<String> = [
        "m3u8", "hls", "mp4", "mov", "m4v", "m4a", "mp3", "aac", "3gp",
    ]

    static func preferredKind(for result: PlayResult,
                              preferMPV: Bool = AppStore.shared.settings.preferMPVPlayer,
                              preferFS: Bool = AppStore.shared.settings.preferFSPlayer,
                              titleHint: String = "") -> PlayerEngineKind {
        var base = basePreferredKind(for: result, preferMPV: preferMPV, preferFS: preferFS)
        // AV 明确不支持的容器/编码绝不自动落 AV（无后缀 mkv、REMUX
        // 线索、format 与真实容器不一致时兜底），直走 mpv/FS。
        // lease 未带 format 时集名是唯一线索（.mkv/REMUX/TrueHD），
        // 调用方须传 titleHint，否则判定 unknown 兜底会落 AV 黑屏
        // （2026-12-23 小窗看门狗实测）。
        if base == .avPlayer,
           case .unsupported = avPlayerSupport(for: result, titleHint: titleHint) {
            base = isMPVAvailable ? .mpv : (isFSAvailable ? .fsPlayer : .avPlayer)
        }
        // 已知失败组合不重试：同 host+格式类某引擎刚失败（如 mpv
        // m3u8 TLS 全灭），直接选另一引擎，省一轮失败等待。兜底目标
        // 同样尊重 AV 不支持判定（mpv 失败的 mkv 兜 FS，不兜 AV）。
        let other = fallbackKind(from: base, for: result, titleHint: titleHint)
        if other != base,
           EngineFailureMemory.isKnownFailed(kind: base, result: result),
           !EngineFailureMemory.isKnownFailed(kind: other, result: result) {
            return other
        }
        return base
    }

    private static func hasNetdiskUA(_ result: PlayResult) -> Bool {
        result.headers.contains {
            $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame
                && $0.value.lowercased().contains("netdisk")
        }
    }

    private static func basePreferredKind(for result: PlayResult,
                                          preferMPV: Bool,
                                          preferFS: Bool) -> PlayerEngineKind {
        if preferFS, isFSAvailable {
            return .fsPlayer
        }
        guard isMPVAvailable else { return .avPlayer }

        // 网盘大文件（chunk lease / 网盘直链，非 HLS）：直走 mpv/FS
        // 吃多连接代理 + 大缓冲，跳过 AVPlayer 单连接白等。
        // HLS 仍走 AV；preferMPV 语义保留；普通 mp4 路由不变。
        let isCloudResult = CloudRangeProxy.isChunkLeaseResult(result)
            || CloudAccelPolicy.policy(for: CloudProvider.detect(
                url: URL(string: result.url) ?? URL(fileURLWithPath: "/"),
                headers: result.headers)).enabled
        if AppStore.shared.settings.cloudAccelEnabled, isCloudResult {
            let fmt = (result.format ?? "").lowercased()
            let ext = URL(string: result.url)?.pathExtension.lowercased() ?? ""
            if fmt != "m3u8", !fmt.contains("mpegurl"), ext != "m3u8" {
                if preferMPV { return .mpv }
                if (fmt.contains("mp4") || ext == "mp4"), isFSAvailable {
                    return .fsPlayer
                }
                return .mpv
            }
        }

        if let format = result.format?.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines), !format.isEmpty {
            if mpvFormats.contains(format) { return .mpv }
            if format.contains("matroska") || format.contains("x-flv")
                || format.contains("x-msvideo") || format.contains("mp2t") {
                return .mpv
            }
            if format == "m3u8" || format == "hls" || format.contains("mpegurl") {
                // HLS 默认 AVPlayer：真机日志 mpv 对该源 m3u8 分片
                // TLS 校验全失败、切 AV 才播（首帧 0.8-4s）；AV 原生
                // HLS 还带 PiP/AirPlay。网盘特殊 UA 除外（见下）。
                return hasNetdiskUA(result) ? .mpv : .avPlayer
            }
            if avPlayerFormats.contains(format) || format.contains("mp4") {
                if preferMPV { return .mpv }
                // 首帧路由 A/B 结论（日志 n=39/44）：mp4 系 FS 中位首帧
                // 2.06s 优于 mpv 2.83s，AV mp4 有有声无画/TLS 史；
                // FS 硬解+PiP，失败看门狗回 AV。MOV/M4V 保持 AV 原生。
                if format.contains("mp4"), isFSAvailable,
                   AppStore.shared.settings.firstFrameRaceEnabled {
                    return .fsPlayer
                }
                return .avPlayer
            }
        }
        let parsedURL = URL(string: result.url)
        let ext = parsedURL?.pathExtension.lowercased() ?? ""
        if mpvFormats.contains(ext) { return .mpv }
        if ext == "m3u8" { return hasNetdiskUA(result) ? .mpv : .avPlayer }
        if preferMPV { return .mpv }

        // 无后缀或需强透传非浏览器 UA（如百度网盘 P2SP UA、Emby 直出流）交 mpv 避免 AVPlayer 403/探测失败。
        let hasCustomUA = result.headers.contains {
            $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame
                && $0.value.lowercased().contains("netdisk")
        }
        if hasCustomUA { return .mpv }
        if ext.isEmpty, result.url.lowercased().contains("/videos/") && result.url.lowercased().contains("/stream") {
            return .mpv
        }
        return .avPlayer
    }
}

/// 引擎失败记忆（分级持久化）：host + 格式类 + line + 引擎。
/// - 瞬时网络失败（超时/502/断连）：仅内存态 30 分钟 TTL，避免节点恢复后被长期锁死；
/// - 确定性解码不兼容（如 AVPlayer 播 HEVC-in-TS 有声无画）：持久化至 UserDefaults（24 小时 TTL），
///   下次冷启动直接命中 mpv，跳过 5~7s 无画面等待；若手动切回成功则立刻清除记录。
enum EngineFailureMemory {
    private struct Entry {
        let at: Date
        let persistent: Bool
    }

    private static let lock = NSLock()
    private static var loaded = false
    private static var failures: [String: Entry] = [:]
    private static let transientTTL: TimeInterval = 30 * 60
    private static let persistentTTL: TimeInterval = 24 * 60 * 60
    private static let maxPersistedEntries = 64
    private static let defaultsKey = "mm.engineFailureMemory.v1"

    /// 判定错误信息是否属于确定性引擎/编码不兼容（可安全持久化 24h）。
    static func isPersistentFailureMessage(_ message: String?) -> Bool {
        guard let message, !message.isEmpty else { return false }
        return message.contains("无画面") || message.contains("仅音频")
    }

    static func formatClass(_ result: PlayResult) -> String {
        let f = (result.format ?? URL(string: result.url)?.pathExtension ?? "").lowercased()
        if f.contains("m3u8") || f.contains("mpegurl") || f == "hls" { return "hls" }
        if f.contains("mp4") || f == "mov" || f == "m4v" { return "mp4" }
        return f.isEmpty ? "unknown" : f
    }

    private static func key(kind: PlayerEngineKind, result: PlayResult) -> String {
        // 含 line 参数：同 host 不同线路后端不同，一条线失败不能
        // 封杀同 host 全部同格式线路（逐线验证实测）。
        // 优先读 302 预解析前的 sourceURL，保留原始 host 与 line 标识。
        let keyURL = result.sourceURL ?? result.url
        let line = URLComponents(string: keyURL)?.queryItems?
            .first(where: { $0.name == "line" })?.value ?? ""
        return "\(URL(string: keyURL)?.host ?? "?")|\(formatClass(result))|\(line)|\(kind.rawValue)"
    }

    private static func loadIfNeededLocked(now: Date = Date()) {
        guard !loaded else { return }
        loaded = true
        guard let raw = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double] else {
            return
        }
        var dirty = false
        for (k, ts) in raw {
            let at = Date(timeIntervalSince1970: ts)
            if now.timeIntervalSince(at) <= persistentTTL {
                failures[k] = Entry(at: at, persistent: true)
            } else {
                dirty = true
            }
        }
        if dirty { savePersistedLocked(now: now) }
    }

    private static func savePersistedLocked(now: Date = Date()) {
        let persisted = failures.compactMap { k, v -> (String, Date)? in
            guard v.persistent, now.timeIntervalSince(v.at) <= persistentTTL else { return nil }
            return (k, v.at)
        }
        if persisted.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            return
        }
        let trimmed = persisted.sorted { $0.1 > $1.1 }.prefix(maxPersistedEntries)
        var dict: [String: Double] = [:]
        dict.reserveCapacity(trimmed.count)
        for (k, at) in trimmed {
            dict[k] = at.timeIntervalSince1970
        }
        UserDefaults.standard.set(dict, forKey: defaultsKey)
    }

    static func recordFailure(kind: PlayerEngineKind,
                              result: PlayResult,
                              persistent: Bool = false) {
        let k = key(kind: kind, result: result)
        let now = Date()
        let becamePersistent = lock.withLock { () -> Bool in
            loadIfNeededLocked(now: now)
            let keepPersistent = persistent || (failures[k]?.persistent == true)
            failures[k] = Entry(at: now, persistent: keepPersistent)
            if keepPersistent {
                savePersistedLocked(now: now)
            }
            return keepPersistent
        }
        AppLogger.shared.log(
            "PLAYER",
            "引擎失败记忆 \(k)（\(becamePersistent ? "持久化24h" : "会话30m")），同组合不再重试"
        )
    }

    static func recordSuccess(kind: PlayerEngineKind, result: PlayResult) {
        let k = key(kind: kind, result: result)
        lock.withLock {
            loadIfNeededLocked()
            guard let removed = failures.removeValue(forKey: k) else { return }
            if removed.persistent {
                savePersistedLocked()
            }
        }
    }

    static func isKnownFailed(kind: PlayerEngineKind, result: PlayResult) -> Bool {
        let k = key(kind: kind, result: result)
        let now = Date()
        return lock.withLock {
            loadIfNeededLocked(now: now)
            guard let entry = failures[k] else { return false }
            let ttl = entry.persistent ? persistentTTL : transientTTL
            if now.timeIntervalSince(entry.at) > ttl {
                failures.removeValue(forKey: k)
                if entry.persistent { savePersistedLocked(now: now) }
                return false
            }
            return true
        }
    }

    static func resetForTests() {
        lock.withLock {
            failures.removeAll()
            loaded = true
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
    }

    /// 模拟冷启动：清空内存缓存，下次查询强制从 UserDefaults 重新加载。
    static func reloadFromDiskForTests() {
        lock.withLock {
            failures.removeAll()
            loaded = false
        }
    }
}

/// 按数据源记住上次真实出画的偏好线路，新剧自动优先选快线并预缓冲，
/// 避免每次进详情页都默认落到慢速首线再手动切线。
enum PreferredLineStore {
    private static let lock = NSLock()
    private static let defaultsKey = "mm.preferredLineBySource.v1"
    private static let maxSources = 64

    static func record(lineName: String, for sourceId: UUID) {
        let trimmed = lineName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
            if map[sourceId.uuidString] == trimmed { return }
            if map.count >= maxSources, map[sourceId.uuidString] == nil {
                map.removeAll()
            }
            map[sourceId.uuidString] = trimmed
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }

    static func preferredLineName(for sourceId: UUID) -> String? {
        lock.withLock {
            let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]
            return map?[sourceId.uuidString]
        }
    }

    static func preferredLineIndex(in lines: [PlayLine], for sourceId: UUID) -> Int? {
        guard let name = preferredLineName(for: sourceId) else { return nil }
        return lines.firstIndex(where: { $0.name == name })
    }

    static func resetForTests() {
        lock.withLock {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
    }
}
