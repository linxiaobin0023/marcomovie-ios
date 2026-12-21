import Foundation

/// 播放引擎种类。安卓版双播放器 ExoPlayer + mpv，iOS 对应 AVPlayer + mpv。
enum PlayerEngineKind: String, CaseIterable {
    case avPlayer
    case mpv

    var displayName: String {
        switch self {
        case .avPlayer: return "AVPlayer"
        case .mpv: return "mpv"
        }
    }
}

/// 按格式自动选引擎。
///
/// AVPlayer 只可靠支持 HLS（m3u8）与 MP4/MOV 系封装；MKV/FLV/AVI/TS
/// 等封装或其中的非系统编码（HEVC 10bit、AC3/DTS 音轨、外挂字幕）
/// 交给 mpv。判定顺序：`PlayResult.format` 提示优先，其次 URL 路径
/// 后缀（忽略 query）；都判不出来时默认 AVPlayer（无后缀直链多为
/// HLS，AVPlayer 可嗅探；失败后用户可在播放页手动切 mpv）。
enum PlayerEngineSelection {
    static var isMPVAvailable: Bool {
        #if MM_MPV_ENGINE
        return true
        #else
        return false
        #endif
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
                              preferMPV: Bool = AppStore.shared.settings.preferMPVPlayer) -> PlayerEngineKind {
        let base = basePreferredKind(for: result, preferMPV: preferMPV)
        // 已知失败组合不重试：同 host+格式类某引擎刚失败（如 mpv
        // m3u8 TLS 全灭），直接选另一引擎，省一轮失败等待。
        let other: PlayerEngineKind = base == .mpv ? .avPlayer : .mpv
        if EngineFailureMemory.isKnownFailed(kind: base, result: result),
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
                                          preferMPV: Bool) -> PlayerEngineKind {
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
                return preferMPV ? .mpv : .avPlayer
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

/// 引擎失败记忆（会话内，30 分钟 TTL）：host + 格式类 + 引擎。
/// 真机日志同一 host 的 m3u8 被 mpv 反复试、反复 TLS 失败再切 AV，
/// 每条线路白等 2-7s。记住后同组合直接走另一引擎。
enum EngineFailureMemory {
    private static var failures: [String: Date] = [:]
    private static let ttl: TimeInterval = 30 * 60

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
    static func recordFailure(kind: PlayerEngineKind, result: PlayResult) {
        failures[key(kind: kind, result: result)] = Date()
        AppLogger.shared.log("PLAYER", "引擎失败记忆 \(key(kind: kind, result: result))，同组合不再重试")
    }
    static func recordSuccess(kind: PlayerEngineKind, result: PlayResult) {
        failures.removeValue(forKey: key(kind: kind, result: result))
    }
    static func isKnownFailed(kind: PlayerEngineKind, result: PlayResult) -> Bool {
        guard let at = failures[key(kind: kind, result: result)] else { return false }
        if Date().timeIntervalSince(at) > ttl {
            failures.removeValue(forKey: key(kind: kind, result: result))
            return false
        }
        return true
    }
    static func resetForTests() { failures.removeAll() }
}
