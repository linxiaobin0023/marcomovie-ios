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
                              preferFS: Bool = AppStore.shared.settings.preferFSPlayer) -> PlayerEngineKind {
        let base = basePreferredKind(for: result, preferMPV: preferMPV, preferFS: preferFS)
        // 已知失败组合不重试：同 host+格式类某引擎刚失败（如 mpv
        // m3u8 TLS 全灭），直接选另一引擎，省一轮失败等待。
        let other = fallbackKind(from: base)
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
