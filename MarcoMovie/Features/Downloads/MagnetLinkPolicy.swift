import Foundation

/// 磁力/BT 不支持策略（2026-12-31 用户决定砍掉低频 BT 功能，
/// 移除 LibTorrent/OpenSSL/BTRuntime 依赖）：只保留磁力链接识别，
/// 所有入口（播放解析、长按下载、添加下载、旧 BT 任务）统一给出
/// 明确不支持提示，不静默失败、不把 magnet: 交给播放器。
/// HTTP 直链与 m3u8 分片下载缓存不受影响。
enum MagnetLinkPolicy {
    static let unsupportedMessage =
        "暂不支持磁力/BT 链接，请换一条线路，或使用 HTTP/m3u8 直链。"

    static func isMagnet(_ string: String) -> Bool {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().hasPrefix("magnet:?")
    }
}
