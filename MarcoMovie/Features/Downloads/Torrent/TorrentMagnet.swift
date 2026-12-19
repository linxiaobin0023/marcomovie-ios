import Foundation

/// 磁力链接解析（纯逻辑，不依赖 libtorrent，可单测）。
///
/// 支持：
/// - `magnet:?xt=urn:btih:<40 位 hex>`（v1 infohash）
/// - `magnet:?xt=urn:btih:<32 位 base32>`（v1 infohash base32 形态）
/// - `magnet:?xt=urn:btmh:<multihash hex>`（v2，1220 前缀为 sha2-256）
/// - `dn=` 显示名、`tr=` tracker（可多个）
struct TorrentMagnet: Equatable {
    /// 原始磁力链接（原样传给 libtorrent）。
    var uri: String
    /// 归一化 infohash（小写 hex；v2 为 multihash hex 全串）。
    var infoHash: String
    var displayName: String?
    var trackers: [String]

    static func isMagnet(_ string: String) -> Bool {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().hasPrefix("magnet:?")
    }

    static func parse(_ string: String) -> TorrentMagnet? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isMagnet(trimmed),
              let components = URLComponents(string: trimmed),
              let queryItems = components.queryItems else { return nil }

        var infoHash: String?
        var displayName: String?
        var trackers: [String] = []

        for item in queryItems {
            switch item.name.lowercased() {
            case "xt":
                guard let value = item.value else { continue }
                let lower = value.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    let hash = String(lower.dropFirst("urn:btih:".count))
                    if hash.count == 40, hash.allSatisfy({ $0.isHexDigit }) {
                        infoHash = hash
                    } else if hash.count == 32, let decoded = base32Decode(hash) {
                        infoHash = decoded.map { String(format: "%02x", $0) }.joined()
                    }
                } else if lower.hasPrefix("urn:btmh:") {
                    let hash = String(lower.dropFirst("urn:btmh:".count))
                    // multihash: 1220 = sha2-256(0x12) + 长度 32(0x20)，总长 68 hex
                    if hash.count == 68, hash.hasPrefix("1220"),
                       hash.allSatisfy({ $0.isHexDigit }) {
                        infoHash = hash
                    }
                }
            case "dn":
                if let value = item.value, !value.isEmpty {
                    displayName = value
                }
            case "tr":
                if let value = item.value, !value.isEmpty {
                    trackers.append(value)
                }
            default:
                continue
            }
        }

        guard let infoHash else { return nil }
        return TorrentMagnet(uri: trimmed, infoHash: infoHash,
                             displayName: displayName, trackers: trackers)
    }

    /// RFC 4648 base32 解码（无填充，大小写不敏感）。
    static func base32Decode(_ string: String) -> Data? {
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        var values: [Character: UInt8] = [:]
        for (index, char) in alphabet.enumerated() {
            values[char] = UInt8(index)
        }
        var buffer: UInt32 = 0
        var bits = 0
        var output = Data()
        for char in string.uppercased() {
            guard let value = values[char] else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((buffer >> UInt32(bits)) & 0xFF))
            }
        }
        return output
    }
}

/// HTTP Range 头解析（边下边播本地服务用，纯逻辑可单测）。
enum HTTPRange {
    /// 解析 `Range: bytes=start-end` / `bytes=start-` / `bytes=-suffix`。
    /// 返回闭区间；非法或超出文件大小返回 nil（调用方回 416）。
    static func parse(_ header: String?, fileSize: Int64) -> ClosedRange<Int64>? {
        guard fileSize > 0 else { return nil }
        guard let header, !header.isEmpty else { return 0...(fileSize - 1) }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        // 只支持单段 range（播放器均发单段）；多段取第一段。
        let spec = trimmed.dropFirst("bytes=".count)
            .split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)

        if startText.isEmpty {
            // 后缀段：最后 N 字节
            guard let suffix = Int64(endText), suffix > 0 else { return nil }
            let start = max(0, fileSize - suffix)
            return start...(fileSize - 1)
        }
        guard let start = Int64(startText), start >= 0, start < fileSize else {
            return nil
        }
        if endText.isEmpty {
            return start...(fileSize - 1)
        }
        guard let end = Int64(endText), end >= start else { return nil }
        return start...min(end, fileSize - 1)
    }
}
