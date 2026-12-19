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
        guard isMPVAvailable else { return .avPlayer }

        if let format = result.format?.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines), !format.isEmpty {
            if mpvFormats.contains(format) { return .mpv }
            if format.contains("matroska") || format.contains("x-flv")
                || format.contains("x-msvideo") || format.contains("mp2t") {
                return .mpv
            }
            if avPlayerFormats.contains(format) || format.contains("mpegurl") || format.contains("mp4") {
                return preferMPV ? .mpv : .avPlayer
            }
        }
        let parsedURL = URL(string: result.url)
        let ext = parsedURL?.pathExtension.lowercased() ?? ""
        if mpvFormats.contains(ext) { return .mpv }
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
