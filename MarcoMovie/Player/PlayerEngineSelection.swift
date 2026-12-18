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

    static func preferredKind(for result: PlayResult) -> PlayerEngineKind {
        if let format = result.format?.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines), !format.isEmpty {
            if mpvFormats.contains(format) { return .mpv }
            if avPlayerFormats.contains(format) { return .avPlayer }
            // format 可能是 "video/x-matroska" 之类 MIME，粗匹配关键字。
            if format.contains("matroska") || format.contains("x-flv")
                || format.contains("x-msvideo") || format.contains("mp2t") {
                return .mpv
            }
            if format.contains("mpegurl") || format.contains("mp4") {
                return .avPlayer
            }
        }
        let ext = URL(string: result.url)?.pathExtension.lowercased() ?? ""
        if mpvFormats.contains(ext) { return .mpv }
        return .avPlayer
    }
}
