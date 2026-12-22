import Foundation

// MARK: - m3u8 分片下载：纯规划层（无网络/IO，可离线单测）
//
// 与现有 HLSPrefetchProxy 的分工：预拉代理解决播放吞吐（改写指向回环），
// 本模块解决离线下载（分片落盘 + 本地 playlist 重写 + 断点续传清单）。
// 规划层只做解析/选码率/命名/本地列表生成；真正下载在 HLSDownloadEngine。

enum HLSDownloadError: Error, LocalizedError, Equatable {
    case notM3U8
    case liveNotDownloadable
    case noSegments
    case unsupportedEncryption(String)
    case httpStatus(Int, String)
    case emptySegment(Int)
    case decryptFailed(Int)
    case incomplete(missing: Int)

    var errorDescription: String? {
        switch self {
        case .notM3U8: return "不是 m3u8 播放列表"
        case .liveNotDownloadable: return "直播流不能下载（无结束标记）"
        case .noSegments: return "播放列表里没有分片"
        case .unsupportedEncryption(let method):
            return "不支持的加密方式 \(method)（仅支持无加密与 AES-128）"
        case .httpStatus(let code, let what): return "\(what) 下载失败（HTTP \(code)）"
        case .emptySegment(let index): return "第 \(index + 1) 个分片为空"
        case .decryptFailed(let index): return "第 \(index + 1) 个分片解密失败"
        case .incomplete(let missing): return "下载未完成，还缺 \(missing) 个分片"
        }
    }
}

/// 主播放列表中的一路码率。
struct HLSVariant: Equatable {
    var url: URL
    var bandwidth: Int?
    var resolution: String?
    var codecs: String?
}

/// 分片加密信息（EXT-X-KEY）。
struct HLSKeyInfo: Equatable {
    var method: String
    var uri: URL?
    /// 显式 IV（16 字节）；nil 时按 media sequence 推导。
    var iv: Data?
}

/// 一个媒体分片。
struct HLSSegmentPlan: Equatable {
    var index: Int
    var url: URL
    var duration: Double
    /// EXT-X-BYTERANGE：(长度, 起始偏移)。
    var byteRange: (length: Int64, offset: Int64)?
    var key: HLSKeyInfo?
    /// EXT-X-MAP 初始化段（fMP4），同一 map 多分片共享。
    var mapURL: URL?
    var mapByteRange: (length: Int64, offset: Int64)?
    var discontinuityBefore: Bool
    /// 落盘文件名（seg_00000.ts / seg_00000.m4s）。
    var localFileName: String

    static func == (lhs: HLSSegmentPlan, rhs: HLSSegmentPlan) -> Bool {
        lhs.index == rhs.index && lhs.url == rhs.url
            && lhs.duration == rhs.duration
            && lhs.byteRange?.length == rhs.byteRange?.length
            && lhs.byteRange?.offset == rhs.byteRange?.offset
            && lhs.key == rhs.key && lhs.mapURL == rhs.mapURL
            && lhs.discontinuityBefore == rhs.discontinuityBefore
            && lhs.localFileName == rhs.localFileName
    }
}

/// 一次 m3u8 下载的完整计划。
struct HLSDownloadPlan: Equatable {
    var sourceURL: URL
    var segments: [HLSSegmentPlan]
    var mediaSequenceStart: Int
    var targetDuration: Int?
    var totalDuration: Double
    var isEncrypted: Bool
    /// 非阻断提示（如独立音频轨未包含、字幕轨未包含）。
    var warnings: [String]

    /// 本地播放列表：分片指向同目录文件；AES-128 已在落盘时解密，
    /// 故去掉 EXT-X-KEY；EXT-X-MAP 改指本地 init 文件。
    func localPlaylistText() -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:6"]
        if let targetDuration {
            lines.append("#EXT-X-TARGETDURATION:\(targetDuration)")
        }
        lines.append("#EXT-X-MEDIA-SEQUENCE:0")
        lines.append("#EXT-X-PLAYLIST-TYPE:VOD")
        var writtenMaps = Set<String>()
        for segment in segments {
            if segment.discontinuityBefore {
                lines.append("#EXT-X-DISCONTINUITY")
            }
            if let mapURL = segment.mapURL {
                let initName = HLSDownloadPlanner.initFileName(for: mapURL)
                if !writtenMaps.contains(initName) {
                    writtenMaps.insert(initName)
                    lines.append("#EXT-X-MAP:URI=\"\(initName)\"")
                }
            }
            lines.append(String(format: "#EXTINF:%.3f,", segment.duration))
            lines.append(segment.localFileName)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// 断点续传清单（落盘 JSON，App 重启后凭此续传/对账）。
struct HLSDownloadManifest: Codable, Equatable {
    var id: UUID
    var title: String
    var sourceURL: String
    var createdAt: Date
    var segmentCount: Int
    /// 已完成分片下标（排序去重）。
    var completedIndexes: [Int]
    var downloadedBytes: Int64
    /// pending / downloading / paused / completed / failed（与 DownloadRecord.state 同口径）。
    var state: String
    var localPlaylistFileName: String

    var progress: Double {
        guard segmentCount > 0 else { return 0 }
        return Double(Set(completedIndexes).count) / Double(segmentCount)
    }

    var remainingIndexes: [Int] {
        let done = Set(completedIndexes)
        return (0..<segmentCount).filter { !done.contains($0) }
    }

    var isComplete: Bool { segmentCount > 0 && remainingIndexes.isEmpty }

    mutating func markCompleted(_ index: Int, bytes: Int64) {
        if !completedIndexes.contains(index) {
            completedIndexes.append(index)
            completedIndexes.sort()
            downloadedBytes += bytes
        }
    }
}

enum HLSDownloadPlanner {

    static func isM3U8Text(_ text: String) -> Bool {
        text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("#EXTM3U")
    }

    static func isMasterPlaylist(_ text: String) -> Bool {
        text.contains("#EXT-X-STREAM-INF")
    }

    /// 解析主播放列表的码率路。
    static func parseVariants(_ text: String, baseURL: URL) -> [HLSVariant] {
        var variants: [HLSVariant] = []
        var pendingAttrs: [String: String]?
        for rawLine in normalizedLines(text) {
            if rawLine.hasPrefix("#EXT-X-STREAM-INF") {
                pendingAttrs = parseAttributes(rawLine)
                continue
            }
            if rawLine.hasPrefix("#") { continue }
            guard let attrs = pendingAttrs,
                  let url = URL(string: rawLine, relativeTo: baseURL)?.absoluteURL
            else { pendingAttrs = nil; continue }
            variants.append(HLSVariant(
                url: url,
                bandwidth: attrs["BANDWIDTH"].flatMap { Int($0) }
                    ?? attrs["AVERAGE-BANDWIDTH"].flatMap { Int($0) },
                resolution: attrs["RESOLUTION"],
                codecs: attrs["CODECS"]))
            pendingAttrs = nil
        }
        return variants
    }

    /// 选码率：有上限取不超过上限的最高路（全超取最低路保能下完），
    /// 无上限取最高路。无带宽信息时保持原序取第一路/最后一路。
    static func chooseVariant(_ variants: [HLSVariant], maxBandwidth: Int?) -> HLSVariant? {
        guard !variants.isEmpty else { return nil }
        let withBandwidth = variants.filter { $0.bandwidth != nil }
        guard !withBandwidth.isEmpty else { return variants.first }
        let sorted = withBandwidth.sorted { ($0.bandwidth ?? 0) < ($1.bandwidth ?? 0) }
        if let maxBandwidth {
            return sorted.last { ($0.bandwidth ?? 0) <= maxBandwidth } ?? sorted.first
        }
        return sorted.last
    }

    /// 解析媒体播放列表为下载计划。直播（无 ENDLIST）与
    /// SAMPLE-AES 等不支持加密直接抛错，绝不下到一半才发现播不了。
    static func plan(mediaPlaylist text: String, baseURL: URL) throws -> HLSDownloadPlan {
        guard isM3U8Text(text) else { throw HLSDownloadError.notM3U8 }
        var segments: [HLSSegmentPlan] = []
        var warnings: [String] = []
        var hasEndList = false
        var mediaSequenceStart = 0
        var targetDuration: Int?
        var pendingDuration: Double = 0
        var pendingByteRange: (length: Int64, offset: Int64)?
        var runningOffsetByURL: [String: Int64] = [:]
        var currentKey: HLSKeyInfo?
        var currentMapURL: URL?
        var currentMapByteRange: (length: Int64, offset: Int64)?
        var discontinuityPending = false

        for line in normalizedLines(text) {
            if line == "#EXT-X-ENDLIST" {
                hasEndList = true
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequenceStart = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)
                    .trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                targetDuration = Int(line.dropFirst("#EXT-X-TARGETDURATION:".count)
                    .trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributes(line)
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentKey = nil
                } else if method == "AES-128" {
                    let uri = attrs["URI"].flatMap {
                        URL(string: $0, relativeTo: baseURL)?.absoluteURL
                    }
                    currentKey = HLSKeyInfo(method: method, uri: uri,
                                            iv: attrs["IV"].flatMap { parseIV($0) })
                } else {
                    throw HLSDownloadError.unsupportedEncryption(method)
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseAttributes(line)
                currentMapURL = attrs["URI"].flatMap {
                    URL(string: $0, relativeTo: baseURL)?.absoluteURL
                }
                currentMapByteRange = attrs["BYTERANGE"].flatMap {
                    parseByteRange($0, previousOffset: 0)
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let spec = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                // 偏移缺省时接续上一分片同 URL 的结束位置，URL 未知先记长度，
                // 在分片行再补偏移（见下方）。
                pendingByteRange = parseByteRange(spec, previousOffset: -1)
            } else if line.hasPrefix("#EXTINF:") {
                let body = line.dropFirst("#EXTINF:".count)
                let durPart = body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                pendingDuration = max(Double(durPart.trimmingCharacters(in: .whitespaces)) ?? 0, 0)
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") {
                discontinuityPending = true
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = parseAttributes(line)
                if let type = attrs["TYPE"], type != "CLOSED-CAPTIONS" {
                    warnings.append("独立\(type == "AUDIO" ? "音频" : type)轨未包含在下载内")
                }
            } else if line.hasPrefix("#") {
                continue
            } else {
                guard let url = URL(string: line, relativeTo: baseURL)?.absoluteURL
                else { continue }
                var byteRange = pendingByteRange
                if let range = byteRange, range.offset < 0 {
                    let previous = runningOffsetByURL[url.absoluteString] ?? 0
                    byteRange = (length: range.length, offset: previous)
                }
                if let range = byteRange {
                    runningOffsetByURL[url.absoluteString] = range.offset + range.length
                }
                let index = segments.count
                segments.append(HLSSegmentPlan(
                    index: index, url: url, duration: pendingDuration,
                    byteRange: byteRange, key: currentKey,
                    mapURL: currentMapURL, mapByteRange: currentMapByteRange,
                    discontinuityBefore: discontinuityPending,
                    localFileName: segmentFileName(index: index, url: url)))
                pendingDuration = 0
                pendingByteRange = nil
                discontinuityPending = false
            }
        }

        guard hasEndList else { throw HLSDownloadError.liveNotDownloadable }
        guard !segments.isEmpty else { throw HLSDownloadError.noSegments }
        return HLSDownloadPlan(
            sourceURL: baseURL,
            segments: segments,
            mediaSequenceStart: mediaSequenceStart,
            targetDuration: targetDuration,
            totalDuration: segments.reduce(0) { $0 + $1.duration },
            isEncrypted: segments.contains { $0.key != nil },
            warnings: warnings)
    }

    // MARK: 命名

    static func segmentFileName(index: Int, url: URL) -> String {
        let ext = sanitizedExtension(url.pathExtension, fallback: "ts")
        return String(format: "seg_%05d.%@", index, ext)
    }

    static func initFileName(for mapURL: URL) -> String {
        // 同一下载内通常只有一个 init；用 URL 哈希区分多 map 场景。
        let hash = mapURL.absoluteString.unicodeScalars.reduce(UInt32(5381)) {
            ($0 &* 33) &+ $1.value
        }
        let ext = sanitizedExtension(mapURL.pathExtension, fallback: "mp4")
        return String(format: "init_%08x.%@", hash, ext)
    }

    private static func sanitizedExtension(_ raw: String, fallback: String) -> String {
        let ext = raw.lowercased().filter { $0.isLetter || $0.isNumber }
        // 伪装分片（.png/.jpg 实为 TS）落盘改 .ts，避免播放器按扩展名误判。
        if ["png", "jpg", "jpeg", "gif", "webp", "html", "txt"].contains(ext) {
            return "ts"
        }
        return ext.isEmpty || ext.count > 5 ? fallback : ext
    }

    /// 下载目录名清洗（标题 → 安全目录名）。
    static func sanitizedDirectoryName(_ title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var name = title.components(separatedBy: illegal).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." { name = "未命名下载" }
        return String(name.prefix(80))
    }

    // MARK: 解析小工具

    static func normalizedLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// HLS 属性串解析：KEY=value / KEY="quoted,value"（键统一大写）。
    static func parseAttributes(_ line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var rest = Substring(line[line.index(after: colon)...])
        var attrs: [String: String] = [:]
        while !rest.isEmpty {
            guard let eq = rest.firstIndex(of: "=") else { break }
            let key = String(rest[..<eq]).trimmingCharacters(in: .whitespaces).uppercased()
            let afterEq = rest[rest.index(after: eq)...]
            if afterEq.hasPrefix("\"") {
                let valueStart = afterEq.index(after: afterEq.startIndex)
                guard let valueEnd = afterEq[valueStart...].firstIndex(of: "\"") else { break }
                attrs[key] = String(afterEq[valueStart..<valueEnd])
                rest = afterEq[afterEq.index(after: valueEnd)...]
                if rest.hasPrefix(",") { rest = rest.dropFirst() }
            } else {
                let value = afterEq.prefix(while: { $0 != "," })
                attrs[key] = String(value).trimmingCharacters(in: .whitespaces)
                rest = afterEq.dropFirst(value.count)
                if rest.hasPrefix(",") { rest = rest.dropFirst() }
            }
        }
        return attrs
    }

    /// "length@offset" / "length"（offset 缺省用 previousOffset，-1 表示待补）。
    static func parseByteRange(_ spec: String, previousOffset: Int64)
        -> (length: Int64, offset: Int64)? {
        let parts = spec.trimmingCharacters(in: .whitespaces)
            .split(separator: "@").map(String.init)
        guard let first = parts.first, let length = Int64(first), length > 0
        else { return nil }
        if parts.count > 1, let offset = Int64(parts[1]) {
            return (length: length, offset: offset)
        }
        return (length: length, offset: previousOffset)
    }

    /// IV 十六进制（可带 0x 前缀）→ 16 字节（不足左补零）。
    static func parseIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if hex.hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        guard !hex.isEmpty, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        if hex.count % 2 == 1 { hex = "0" + hex }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        if bytes.count < 16 {
            bytes = Array(repeating: 0, count: 16 - bytes.count) + bytes
        }
        return Data(bytes.suffix(16))
    }

    /// 无显式 IV 时按 media sequence 推导（大端 128 位）。
    static func sequenceIV(mediaSequence: Int) -> Data {
        var value = UInt64(max(mediaSequence, 0))
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in stride(from: 15, through: 8, by: -1) {
            bytes[i] = UInt8(value & 0xFF)
            value >>= 8
        }
        return Data(bytes)
    }
}
