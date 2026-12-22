import Foundation

// MARK: - 直播 / EPG 模块（已接线：订阅导入 → AppStore.liveSources；UI 入口待用户确认，未暴露）
//
// 本文件只含纯值模型与纯解析器（无网络、无 UI、无 AppStore 依赖），
// 可离线单测。接线点见 docs/直播EPG与m3u8下载-方案与接入清单.md：
// SubscriptionParser 解析 lives → 本模块 LiveSourceConfig；
// 拉取 url 文本 → LivePlaylistParser → [LiveGroup]；
// 播放时把 LiveChannel.lines 依次交给现有播放器（失败换线），
// headers 透传 PlayResult.headers，强制硬解等播放策略不变。

/// TVBox/CatVod 配置 `lives` 数组中的一组直播源。
struct LiveSourceConfig: Identifiable, Codable, Equatable {
    var id: UUID
    /// 所属订阅 id（订阅刷新/删除时整组替换；旧数据缺失为 nil）。
    var subscriptionId: UUID?
    /// 组名，如「央视」「地方台」或配置作者命名。
    var name: String
    /// 0 = url 指向 txt/m3u 频道表（通行形态）；其余值保留原样，
    /// 若条目内联 groups/channels 则直接解析内联频道。
    var type: Int
    /// 频道表地址（txt 或 m3u/m3u8 列表）。
    var url: String?
    /// EPG 接口模板，如 `https://…/epg/{name}/{date}`（diyp 风格 JSON）
    /// 或 XMLTV 文件地址（无占位符时按 XMLTV 解析）。
    var epg: String?
    /// 台标模板，如 `https://…/logo/{name}.png`。
    var logo: String?
    /// 播放/拉取请求头（ua 字段归一为 User-Agent）。
    var headers: [String: String]
    /// 回看模板（FongMi 风格占位符，见 LiveEPG.catchupURL）。
    var catchup: String?
    /// EPG 日期所用时区偏移小时数（如 8），nil 用设备时区。
    var timeZoneOffsetHours: Double?
    /// 配置里内联的分组频道（type 非 0 或无 url 时可能存在）。
    var inlineGroups: [LiveGroup]

    init(id: UUID = UUID(), subscriptionId: UUID? = nil, name: String, type: Int = 0, url: String? = nil,
         epg: String? = nil, logo: String? = nil, headers: [String: String] = [:],
         catchup: String? = nil, timeZoneOffsetHours: Double? = nil,
         inlineGroups: [LiveGroup] = []) {
        self.id = id
        self.subscriptionId = subscriptionId
        self.name = name
        self.type = type
        self.url = url
        self.epg = epg
        self.logo = logo
        self.headers = headers
        self.catchup = catchup
        self.timeZoneOffsetHours = timeZoneOffsetHours
        self.inlineGroups = inlineGroups
    }

    /// 从订阅配置 lives 的一个条目解析；无法识别返回 nil（调用方计数提示，
    /// 不静默丢弃——与现有 livesCount 提示口径一致）。
    static func parse(dict: [String: Any], baseURL: URL?) -> LiveSourceConfig? {
        let name = LiveParseHelpers.string(dict["name"]) ?? "直播"
        let type = LiveParseHelpers.int(dict["type"]) ?? 0
        let rawURL = LiveParseHelpers.string(dict["url"])
        let url = rawURL.flatMap { LiveParseHelpers.resolve($0, base: baseURL) }
        var headers: [String: String] = [:]
        if let ua = LiveParseHelpers.string(dict["ua"]), !ua.isEmpty {
            headers["User-Agent"] = ua
        }
        if let headerDict = dict["header"] as? [String: Any] {
            for (key, value) in headerDict {
                if let v = LiveParseHelpers.string(value) { headers[key] = v }
            }
        }
        let inline = parseInlineGroups(dict)
        // 既无频道表地址又无内联频道：不是可用的直播组。
        guard url != nil || !inline.isEmpty else { return nil }
        return LiveSourceConfig(
            name: name,
            type: type,
            url: url,
            epg: LiveParseHelpers.string(dict["epg"]),
            logo: LiveParseHelpers.string(dict["logo"]),
            headers: headers,
            catchup: LiveParseHelpers.string(dict["catchup"]),
            timeZoneOffsetHours: LiveParseHelpers.double(dict["timeZone"]),
            inlineGroups: inline)
    }

    /// 内联形态兼容：{"groups":[{"name":..,"channels":[{"name":..,"urls":[..]}]}]}
    /// 与扁平 {"channels":[...]}（归入同名分组）。
    private static func parseInlineGroups(_ dict: [String: Any]) -> [LiveGroup] {
        func channel(_ raw: Any) -> LiveChannel? {
            guard let c = raw as? [String: Any],
                  let name = LiveParseHelpers.string(c["name"]), !name.isEmpty
            else { return nil }
            var urls: [String] = []
            if let list = c["urls"] as? [Any] {
                urls = list.compactMap { LiveParseHelpers.string($0) }
            }
            if let single = LiveParseHelpers.string(c["url"]) { urls.append(single) }
            let lines = urls.flatMap { LivePlaylistParser.parseLineField($0) }
            guard !lines.isEmpty else { return nil }
            return LiveChannel(name: name,
                               tvgId: LiveParseHelpers.string(c["tvgId"]) ?? LiveParseHelpers.string(c["tvg-id"]),
                               logoURL: LiveParseHelpers.string(c["logo"]),
                               lines: lines)
        }
        var groups: [LiveGroup] = []
        if let rawGroups = dict["groups"] as? [Any] {
            for raw in rawGroups {
                guard let g = raw as? [String: Any] else { continue }
                let channels = (g["channels"] as? [Any] ?? []).compactMap(channel)
                if !channels.isEmpty {
                    groups.append(LiveGroup(name: LiveParseHelpers.string(g["name"]) ?? "未分组",
                                            channels: channels))
                }
            }
        }
        if let rawChannels = dict["channels"] as? [Any] {
            let channels = rawChannels.compactMap(channel)
            if !channels.isEmpty {
                groups.append(LiveGroup(name: LiveParseHelpers.string(dict["name"]) ?? "直播",
                                        channels: channels))
            }
        }
        return groups
    }
}

/// 直播分组（如「央视」「卫视」）。
struct LiveGroup: Identifiable, Codable, Equatable {
    var name: String
    var channels: [LiveChannel]
    var id: String { name }

    init(name: String, channels: [LiveChannel]) {
        self.name = name
        self.channels = channels
    }
}

/// 一个频道的一条线路（同频道多线路失败自动换线）。
struct LiveLine: Codable, Equatable, Hashable {
    var url: String
    /// 线路备注（txt 格式 url$备注 / m3u 同名多条时自动编号）。
    var label: String?
    /// 该线路专属请求头（EXTVLCOPT 的 UA/Referer）。
    var headers: [String: String]

    init(url: String, label: String? = nil, headers: [String: String] = [:]) {
        self.url = url
        self.label = label
        self.headers = headers
    }
}

/// 一个直播频道。
struct LiveChannel: Identifiable, Codable, Equatable {
    var name: String
    /// EPG 匹配键（tvg-id），缺失时用频道名匹配。
    var tvgId: String?
    var logoURL: String?
    var lines: [LiveLine]
    /// 回看模板（m3u catchup-source），优先于源级 catchup。
    var catchupSource: String?

    var id: String { (tvgId ?? name) + "|" + (lines.first?.url ?? "") }
    /// EPG 查询名：优先 tvg-id（diyp 接口按台名查时多数配置 tvg-id 即台名）。
    var epgName: String { tvgId ?? name }

    init(name: String, tvgId: String? = nil, logoURL: String? = nil,
         lines: [LiveLine], catchupSource: String? = nil) {
        self.name = name
        self.tvgId = tvgId
        self.logoURL = logoURL
        self.lines = lines
        self.catchupSource = catchupSource
    }
}

/// 频道表解析结果。
struct LivePlaylist: Equatable {
    var groups: [LiveGroup]
    /// m3u 头 x-tvg-url / url-tvg 声明的 EPG 地址（配置未给 epg 时兜底）。
    var epgURL: String?
    var channelCount: Int { groups.reduce(0) { $0 + $1.channels.count } }
}

// MARK: - 频道表解析（m3u / txt 双格式）

enum LivePlaylistParser {

    /// 自动判格式：含 #EXTM3U/#EXTINF 走 m3u，否则走 txt（分组,#genre#）。
    static func parse(text: String) -> LivePlaylist {
        let cleaned = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        if cleaned.contains("#EXTM3U") || cleaned.contains("#EXTINF") {
            return parseM3U(cleaned)
        }
        return parseTXT(cleaned)
    }

    /// txt 线路字段：`url1$备注#url2#url3$备注` → 多条线路。
    static func parseLineField(_ field: String) -> [LiveLine] {
        field.split(separator: "#", omittingEmptySubsequences: true).compactMap { part in
            let pieces = part.split(separator: "$", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard let url = pieces.first, isPlayableURL(url) else { return nil }
            return LiveLine(url: url, label: pieces.count > 1 && !pieces[1].isEmpty ? pieces[1] : nil)
        }
    }

    static func isPlayableURL(_ s: String) -> Bool {
        let lower = s.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("rtmp://") || lower.hasPrefix("rtsp://")
    }

    // MARK: txt 格式
    //   央视,#genre#
    //   CCTV1,https://…/cctv1.m3u8#https://…/backup.m3u8$备用
    static func parseTXT(_ text: String) -> LivePlaylist {
        var builder = GroupBuilder()
        var currentGroup = "未分组"
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("//") else { continue }
            guard let comma = line.firstIndex(of: ",") else { continue }
            let name = String(line[..<comma]).trimmingCharacters(in: .whitespaces)
            let rest = String(line[line.index(after: comma)...])
                .trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("#genre#") {
                currentGroup = name.isEmpty ? "未分组" : name
                continue
            }
            guard !name.isEmpty else { continue }
            let lines = parseLineField(rest)
            guard !lines.isEmpty else { continue }
            builder.add(group: currentGroup,
                        channel: LiveChannel(name: name, lines: lines))
        }
        return LivePlaylist(groups: builder.groups, epgURL: nil)
    }

    // MARK: m3u 格式
    //   #EXTM3U x-tvg-url="https://…/epg.xml"
    //   #EXTINF:-1 tvg-id="CCTV1" tvg-logo="https://…/cctv1.png" group-title="央视",CCTV1
    //   #EXTVLCOPT:http-user-agent=…
    //   https://…/cctv1.m3u8
    static func parseM3U(_ text: String) -> LivePlaylist {
        var builder = GroupBuilder()
        var epgURL: String?
        var pending: (name: String, attrs: [String: String])?
        var pendingHeaders: [String: String] = [:]
        var currentGroup = "未分组"

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXTM3U") {
                let attrs = parseAttributes(line)
                epgURL = attrs["x-tvg-url"] ?? attrs["url-tvg"] ?? epgURL
                continue
            }
            if line.hasPrefix("#EXTINF") {
                let attrs = parseAttributes(line)
                // 频道名在最后一个逗号之后（属性值里可能含逗号）。
                let name: String
                if let comma = line.lastIndex(of: ",") {
                    name = String(line[line.index(after: comma)...])
                        .trimmingCharacters(in: .whitespaces)
                } else {
                    name = attrs["tvg-name"] ?? ""
                }
                pending = (name: name.isEmpty ? (attrs["tvg-name"] ?? "未命名频道") : name,
                           attrs: attrs)
                pendingHeaders = [:]
                continue
            }
            if line.hasPrefix("#EXTVLCOPT:") {
                let body = String(line.dropFirst("#EXTVLCOPT:".count))
                if let eq = body.firstIndex(of: "=") {
                    let key = String(body[..<eq]).lowercased()
                    let value = String(body[body.index(after: eq)...])
                    if key == "http-user-agent" { pendingHeaders["User-Agent"] = value }
                    if key == "http-referrer" || key == "http-referer" {
                        pendingHeaders["Referer"] = value
                    }
                }
                continue
            }
            if line.hasPrefix("#EXTGRP:") {
                currentGroup = String(line.dropFirst("#EXTGRP:".count))
                    .trimmingCharacters(in: .whitespaces)
                continue
            }
            if line.hasPrefix("#") { continue }
            // URL 行
            guard isPlayableURL(line) else { pending = nil; continue }
            let info = pending ?? (name: "未命名频道", attrs: [:])
            let group = info.attrs["group-title"] ?? currentGroup
            let channel = LiveChannel(
                name: info.name,
                tvgId: info.attrs["tvg-id"],
                logoURL: info.attrs["tvg-logo"],
                lines: [LiveLine(url: line, headers: pendingHeaders)],
                catchupSource: info.attrs["catchup-source"])
            builder.add(group: group.isEmpty ? "未分组" : group, channel: channel)
            pending = nil
            pendingHeaders = [:]
        }
        return LivePlaylist(groups: builder.groups, epgURL: epgURL)
    }

    /// 解析 `key="value"` 属性串（值可含空格/逗号，引号定界）。
    static func parseAttributes(_ line: String) -> [String: String] {
        var attrs: [String: String] = [:]
        var rest = Substring(line)
        while let eq = rest.firstIndex(of: "=") {
            let keyPart = rest[..<eq]
            guard let keyStart = keyPart.lastIndex(where: { $0 == " " || $0 == "\t" }) else { break }
            let key = String(keyPart[keyPart.index(after: keyStart)...]).lowercased()
            let afterEq = rest[rest.index(after: eq)...]
            if afterEq.hasPrefix("\"") {
                let valueStart = afterEq.index(after: afterEq.startIndex)
                guard let valueEnd = afterEq[valueStart...].firstIndex(of: "\"") else { break }
                attrs[key] = String(afterEq[valueStart..<valueEnd])
                rest = afterEq[afterEq.index(after: valueEnd)...]
            } else {
                let value = afterEq.prefix(while: { $0 != " " && $0 != "\t" && $0 != "," })
                attrs[key] = String(value)
                rest = afterEq.dropFirst(value.count)
            }
        }
        return attrs
    }

    /// 分组保序 + 同组同名频道合并线路（去重 URL）。
    private struct GroupBuilder {
        private(set) var groups: [LiveGroup] = []
        private var groupIndex: [String: Int] = [:]

        mutating func add(group: String, channel: LiveChannel) {
            let gi: Int
            if let existing = groupIndex[group] {
                gi = existing
            } else {
                gi = groups.count
                groupIndex[group] = gi
                groups.append(LiveGroup(name: group, channels: []))
            }
            if let ci = groups[gi].channels.firstIndex(where: { $0.name == channel.name }) {
                var merged = groups[gi].channels[ci]
                for line in channel.lines where !merged.lines.contains(where: { $0.url == line.url }) {
                    merged.lines.append(line)
                }
                if merged.tvgId == nil { merged.tvgId = channel.tvgId }
                if merged.logoURL == nil { merged.logoURL = channel.logoURL }
                if merged.catchupSource == nil { merged.catchupSource = channel.catchupSource }
                groups[gi].channels[ci] = merged
            } else {
                groups[gi].channels.append(channel)
            }
        }
    }
}

// MARK: - 小工具（与 SubscriptionParser 私有 helper 同口径，独立复制避免改主线）

enum LiveParseHelpers {
    static func string(_ value: Any?) -> String? {
        switch value {
        case let s as String:
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let n as NSNumber:
            return n.stringValue
        default:
            return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func resolve(_ raw: String, base: URL?) -> String? {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        guard let base, let resolved = URL(string: raw, relativeTo: base)?.absoluteURL,
              resolved.scheme == "http" || resolved.scheme == "https"
        else { return nil }
        return resolved.absoluteString
    }
}
