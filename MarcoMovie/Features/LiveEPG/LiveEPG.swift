import Foundation

// MARK: - EPG 节目单（diyp JSON + XMLTV 双格式，纯解析）

/// 一条节目。
struct EPGProgram: Codable, Equatable {
    var title: String
    var start: Date
    var end: Date
    var desc: String?

    init(title: String, start: Date, end: Date, desc: String? = nil) {
        self.title = title
        self.start = start
        self.end = end
        self.desc = desc
    }

    func isLive(at date: Date) -> Bool { start <= date && date < end }
    /// 已播进度 0...1（未开始 0，已结束 1）。
    func progress(at date: Date) -> Double {
        let total = end.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(max(date.timeIntervalSince(start) / total, 0), 1)
    }
}

enum LiveEPG {

    // MARK: 模板展开

    /// EPG 接口地址：`{name}`/`{channel}` 频道名（百分号编码）、
    /// `{date}` 当地日期 yyyy-MM-dd。无占位符时原样返回（XMLTV 文件）。
    static func epgURL(template: String, channelName: String, date: Date,
                       timeZone: TimeZone = .current) -> String {
        let encoded = channelName.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? channelName
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return template
            .replacingOccurrences(of: "{name}", with: encoded)
            .replacingOccurrences(of: "{channel}", with: encoded)
            .replacingOccurrences(of: "{date}", with: formatter.string(from: date))
    }

    /// 台标地址：`{name}` 频道名模板展开；频道自带 logo 优先（调用方决定）。
    static func logoURL(template: String, channelName: String) -> String {
        let encoded = channelName.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? channelName
        return template.replacingOccurrences(of: "{name}", with: encoded)
    }

    /// 是否 diyp 风格按频道查询（模板含占位符），否则按 XMLTV 整表解析。
    static func isPerChannelTemplate(_ template: String) -> Bool {
        template.contains("{name}") || template.contains("{channel}")
    }

    // MARK: diyp JSON
    //   {"epg_data":[{"start":"08:00","end":"09:30","title":"新闻","desc":"…"}]}
    // 兼容变体：根数组、{"data":[…]}、startTime/endTime、name/programme 标题键、
    // 完整日期时间 "2026-12-22 08:00:00"。end<=start 视为跨午夜 +1 天。

    static func parseDiypJSON(_ data: Data, date: Date,
                              timeZone: TimeZone = .current) -> [EPGProgram] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let rawList: [Any]
        if let array = root as? [Any] {
            rawList = array
        } else if let dict = root as? [String: Any] {
            rawList = (dict["epg_data"] as? [Any])
                ?? (dict["data"] as? [Any])
                ?? (dict["list"] as? [Any])
                ?? []
        } else {
            rawList = []
        }
        var programs: [EPGProgram] = []
        for raw in rawList {
            guard let item = raw as? [String: Any] else { continue }
            let title = LiveParseHelpers.string(item["title"])
                ?? LiveParseHelpers.string(item["name"])
                ?? LiveParseHelpers.string(item["programme"])
            guard let title, !title.isEmpty,
                  let startRaw = LiveParseHelpers.string(item["start"])
                      ?? LiveParseHelpers.string(item["startTime"]),
                  let endRaw = LiveParseHelpers.string(item["end"])
                      ?? LiveParseHelpers.string(item["endTime"]),
                  let start = parseTime(startRaw, on: date, timeZone: timeZone),
                  var end = parseTime(endRaw, on: date, timeZone: timeZone)
            else { continue }
            if end <= start { end = end.addingTimeInterval(24 * 3600) }
            programs.append(EPGProgram(
                title: title, start: start, end: end,
                desc: LiveParseHelpers.string(item["desc"])))
        }
        return programs.sorted { $0.start < $1.start }
    }

    /// "HH:mm" / "HH:mm:ss"（落在 date 当天）或完整日期时间。
    static func parseTime(_ raw: String, on date: Date, timeZone: TimeZone) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let fullFormats = ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
                           "yyyy/MM/dd HH:mm:ss", "yyyy/MM/dd HH:mm"]
        for format in fullFormats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            if let parsed = formatter.date(from: trimmed) { return parsed }
        }
        let parts = trimmed.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, (0...23).contains(parts[0]), (0...59).contains(parts[1])
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        components.hour = parts[0]
        components.minute = parts[1]
        components.second = parts.count > 2 ? min(max(parts[2], 0), 59) : 0
        return calendar.date(from: components)
    }

    // MARK: XMLTV
    //   <tv><channel id="cctv1"><display-name>CCTV1</display-name></channel>
    //   <programme start="20261222080000 +0800" stop="…" channel="cctv1">
    //     <title>新闻</title><desc>…</desc></programme></tv>

    /// 返回 channelId/displayName → 节目表（两个键都登记，方便按 tvg-id 或台名查）。
    static func parseXMLTV(_ data: Data) -> [String: [EPGProgram]] {
        let delegate = XMLTVDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        var table: [String: [EPGProgram]] = [:]
        for (channelId, programs) in delegate.programsByChannel {
            let sorted = programs.sorted { $0.start < $1.start }
            table[channelId] = sorted
            if let displayName = delegate.displayNameByChannel[channelId],
               table[displayName] == nil {
                table[displayName] = sorted
            }
        }
        return table
    }

    /// XMLTV 时间 "yyyyMMddHHmmss +0800"（时区可缺省，按 +0800 兜底——
    /// 国内 XMLTV 源绝大多数为东八区；带时区时严格按声明解析）。
    static func parseXMLTVTime(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let formats = ["yyyyMMddHHmmss Z", "yyyyMMddHHmmssZ", "yyyyMMddHHmmss"]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if format == "yyyyMMddHHmmss" {
                formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
            }
            if let parsed = formatter.date(from: trimmed) { return parsed }
        }
        return nil
    }

    // MARK: 查询

    /// 当前节目与下一节目（节目表可未排序）。
    static func nowNext(_ programs: [EPGProgram], at date: Date)
        -> (now: EPGProgram?, next: EPGProgram?) {
        let sorted = programs.sorted { $0.start < $1.start }
        let now = sorted.last { $0.isLive(at: date) }
        let next = sorted.first { $0.start > date }
        return (now, next)
    }

    // MARK: 回看（catchup）

    /// 按回看模板拼节目回放地址。占位符（FongMi 通行口径）：
    /// - `{utc}` 节目开始 epoch 秒，`{lutc}` 节目结束 epoch 秒
    /// - `{(b)yyyyMMddHHmmss}` / `{(e)yyyyMMddHHmmss}` 按括号内格式格式化起止
    /// - `{start}` / `{end}` 固定 yyyyMMddHHmmss
    /// 模板可为完整 URL，也可为 query 片段（如 `?playseek={start}-{end}`，
    /// 此时拼到直播地址后）。无模板返回 nil（该源不支持回看，不臆造）。
    static func catchupURL(template: String?, liveURL: String, program: EPGProgram,
                           timeZone: TimeZone = .current) -> String? {
        guard let template, !template.isEmpty else { return nil }
        var result = template
        result = result.replacingOccurrences(
            of: "{utc}", with: String(Int(program.start.timeIntervalSince1970)))
        result = result.replacingOccurrences(
            of: "{lutc}", with: String(Int(program.end.timeIntervalSince1970)))
        result = expandFormatted(result, marker: "(b)", date: program.start, timeZone: timeZone)
        result = expandFormatted(result, marker: "(e)", date: program.end, timeZone: timeZone)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMddHHmmss"
        result = result.replacingOccurrences(of: "{start}", with: formatter.string(from: program.start))
        result = result.replacingOccurrences(of: "{end}", with: formatter.string(from: program.end))
        if result.hasPrefix("http://") || result.hasPrefix("https://") {
            return result
        }
        // query 片段拼接到直播地址（已有 query 时用 & 连接 ? 后的部分）。
        if result.hasPrefix("?") {
            return liveURL.contains("?")
                ? liveURL + "&" + String(result.dropFirst())
                : liveURL + result
        }
        return liveURL + result
    }

    private static func expandFormatted(_ template: String, marker: String,
                                        date: Date, timeZone: TimeZone) -> String {
        var result = template
        let open = "{" + marker
        while let start = result.range(of: open),
              let close = result[start.upperBound...].firstIndex(of: "}") {
            let format = String(result[start.upperBound..<close])
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            result.replaceSubrange(start.lowerBound...close,
                                   with: formatter.string(from: date))
        }
        return result
    }
}

// MARK: - XMLTV 解析委托

private final class XMLTVDelegate: NSObject, XMLParserDelegate {
    var displayNameByChannel: [String: String] = [:]
    var programsByChannel: [String: [EPGProgram]] = [:]

    private var currentChannelId: String?
    private var currentProgram: (channel: String, start: Date, end: Date)?
    private var currentTitle = ""
    private var currentDesc = ""
    private var textBuffer = ""
    private var inDisplayName = false
    private var inTitle = false
    private var inDesc = false

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        textBuffer = ""
        switch elementName {
        case "channel":
            currentChannelId = attributeDict["id"]
        case "display-name":
            inDisplayName = true
        case "programme":
            if let channel = attributeDict["channel"],
               let startRaw = attributeDict["start"],
               let stopRaw = attributeDict["stop"],
               let start = LiveEPG.parseXMLTVTime(startRaw),
               let end = LiveEPG.parseXMLTVTime(stopRaw) {
                currentProgram = (channel, start, end)
                currentTitle = ""
                currentDesc = ""
            } else {
                currentProgram = nil
            }
        case "title":
            inTitle = currentProgram != nil
        case "desc":
            inDesc = currentProgram != nil
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "display-name":
            if inDisplayName, let id = currentChannelId, !text.isEmpty,
               displayNameByChannel[id] == nil {
                displayNameByChannel[id] = text
            }
            inDisplayName = false
        case "channel":
            currentChannelId = nil
        case "title":
            if inTitle { currentTitle = text }
            inTitle = false
        case "desc":
            if inDesc { currentDesc = text }
            inDesc = false
        case "programme":
            if let program = currentProgram, !currentTitle.isEmpty {
                programsByChannel[program.channel, default: []].append(EPGProgram(
                    title: currentTitle, start: program.start, end: program.end,
                    desc: currentDesc.isEmpty ? nil : currentDesc))
            }
            currentProgram = nil
        default:
            break
        }
        textBuffer = ""
    }
}
