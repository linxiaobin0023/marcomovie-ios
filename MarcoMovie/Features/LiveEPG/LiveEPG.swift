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

    // MARK: 静态缓存 Formatter（线程安全）+ 纯整数公历换算（零 DateFormatter 分配）

    private static let formatterLock = NSLock()
    private static var formattersByFormat: [String: DateFormatter] = [:]

    private static func formatDate(_ date: Date, format: String, timeZone: TimeZone) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let formatter: DateFormatter
        if let cached = formattersByFormat[format] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.locale = Locale(identifier: "en_US_POSIX")
            created.calendar = Calendar(identifier: .gregorian)
            created.dateFormat = format
            if formattersByFormat.count < 32 {
                formattersByFormat[format] = created
            }
            formatter = created
        }
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    /// Howard Hinnant 公历日期 → Unix 天数（1970-01-01 = 0），O(1) 纯整数运算。
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    private static func isValidGregorian(year: Int, month: Int, day: Int) -> Bool {
        guard year >= 1900, year <= 2999, (1...12).contains(month), day >= 1 else {
            return false
        }
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = leap ? 29 : 28
        default: return false
        }
        return day <= maxDay
    }

    private static func parseASCIIInt(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty else { return nil }
        var acc = 0
        for b in bytes {
            guard b >= 48 && b <= 57 else { return nil }
            acc = acc * 10 + Int(b - 48)
        }
        return acc
    }

    private static func dateFromCivil(year: Int, month: Int, day: Int,
                                      hour: Int, minute: Int, second: Int,
                                      offsetSeconds: Int) -> Date? {
        guard isValidGregorian(year: year, month: month, day: day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }
        let days = daysFromCivil(year: year, month: month, day: day)
        let utcSeconds = days * 86400
            + Int64(hour) * 3600 + Int64(minute) * 60 + Int64(second)
            - Int64(offsetSeconds)
        return Date(timeIntervalSince1970: TimeInterval(utcSeconds))
    }

    private static func dateInTimeZone(year: Int, month: Int, day: Int,
                                       hour: Int, minute: Int, second: Int,
                                       timeZone: TimeZone) -> Date? {
        guard isValidGregorian(year: year, month: month, day: day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }
        // 固定偏移时区（UTC / +0800 / Asia/Shanghai 等无夏令时跳变）：零 Calendar 分配。
        if timeZone.nextDaylightSavingTimeTransition == nil {
            return dateFromCivil(year: year, month: month, day: day,
                                 hour: hour, minute: minute, second: second,
                                 offsetSeconds: timeZone.secondsFromGMT())
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = hour; comps.minute = minute; comps.second = second
        return calendar.date(from: comps)
    }

    // MARK: 模板展开

    /// EPG 接口地址：`{name}`/`{channel}` 频道名（百分号编码）、
    /// `{date}` 当地日期 yyyy-MM-dd。无占位符时原样返回（XMLTV 文件）。
    static func epgURL(template: String, channelName: String, date: Date,
                       timeZone: TimeZone = .current) -> String {
        let encoded = channelName.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? channelName
        let dateText = template.contains("{date}")
            ? formatDate(date, format: "yyyy-MM-dd", timeZone: timeZone) : ""
        return template
            .replacingOccurrences(of: "{name}", with: encoded)
            .replacingOccurrences(of: "{channel}", with: encoded)
            .replacingOccurrences(of: "{date}", with: dateText)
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
        programs.reserveCapacity(rawList.count)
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

    /// "HH:mm" / "HH:mm:ss"（落在 date 当天）或完整日期时间 "yyyy[-/]MM[-/]dd HH:mm[:ss]"。
    /// 纯 ASCII 整数解析，避免单次调用分配 4 个 ICU DateFormatter。
    static func parseTime(_ raw: String, on date: Date, timeZone: TimeZone) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let bytes = Array(trimmed.utf8)
        // 完整日期时间：yyyy-MM-dd HH:mm[:ss] 或 yyyy/MM/dd HH:mm[:ss]（长度 16 或 19）
        if bytes.count == 16 || bytes.count == 19 {
            let sep = bytes[4]
            if (sep == 45 || sep == 47), bytes[7] == sep, bytes[10] == 32, bytes[13] == 58 {
                if let year = parseASCIIInt(bytes[0..<4]),
                   let month = parseASCIIInt(bytes[5..<7]),
                   let day = parseASCIIInt(bytes[8..<10]),
                   let hour = parseASCIIInt(bytes[11..<13]),
                   let minute = parseASCIIInt(bytes[14..<16]) {
                    let second: Int
                    if bytes.count == 19 {
                        guard bytes[16] == 58,
                              let s = parseASCIIInt(bytes[17..<19]) else { return nil }
                        second = s
                    } else {
                        second = 0
                    }
                    return dateInTimeZone(year: year, month: month, day: day,
                                          hour: hour, minute: minute, second: second,
                                          timeZone: timeZone)
                }
            }
        }
        // 短时间："HH:mm" / "HH:mm:ss"（落在 date 当天）
        let parts = trimmed.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, (0...23).contains(parts[0]), (0...59).contains(parts[1])
        else { return nil }
        let sec = parts.count > 2 ? min(max(parts[2], 0), 59) : 0
        if timeZone.nextDaylightSavingTimeTransition == nil {
            let offset = Int64(timeZone.secondsFromGMT())
            let localSeconds = Int64(floor(date.timeIntervalSince1970)) + offset
            let dayFloor = localSeconds >= 0
                ? (localSeconds / 86400) * 86400
                : ((localSeconds - 86399) / 86400) * 86400
            let targetUTC = dayFloor + Int64(parts[0]) * 3600 + Int64(parts[1]) * 60 + Int64(sec) - offset
            return Date(timeIntervalSince1970: TimeInterval(targetUTC))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        components.hour = parts[0]
        components.minute = parts[1]
        components.second = sec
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

    /// XMLTV 时间 "yyyyMMddHHmmss +0800" / "yyyyMMddHHmmss+0800" / "yyyyMMddHHmmssZ" /
    /// "yyyyMMddHHmmss"（时区缺省按 +0800 兜底；带时区严格按声明解析）。
    /// 纯 ASCII 整数 + 公历算术 O(1) 实现，避免每条 programme 分配 ICU DateFormatter。
    static func parseXMLTVTime(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let bytes = Array(trimmed.utf8)
        guard bytes.count >= 14,
              let year = parseASCIIInt(bytes[0..<4]),
              let month = parseASCIIInt(bytes[4..<6]),
              let day = parseASCIIInt(bytes[6..<8]),
              let hour = parseASCIIInt(bytes[8..<10]),
              let minute = parseASCIIInt(bytes[10..<12]),
              let second = parseASCIIInt(bytes[12..<14])
        else { return nil }

        var tzIndex = 14
        while tzIndex < bytes.count, bytes[tzIndex] == 32 { tzIndex += 1 }
        let offsetSeconds: Int
        if tzIndex == bytes.count {
            offsetSeconds = 8 * 3600 // 缺省东八区兜底
        } else if tzIndex + 1 == bytes.count, (bytes[tzIndex] == 90 || bytes[tzIndex] == 122) {
            offsetSeconds = 0 // 'Z' / 'z'
        } else if tzIndex + 5 == bytes.count,
                  (bytes[tzIndex] == 43 || bytes[tzIndex] == 45),
                  let tzHour = parseASCIIInt(bytes[(tzIndex + 1)..<(tzIndex + 3)]),
                  let tzMin = parseASCIIInt(bytes[(tzIndex + 3)..<(tzIndex + 5)]),
                  tzHour <= 23, tzMin <= 59 {
            let sign = bytes[tzIndex] == 45 ? -1 : 1
            offsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
        } else {
            return nil
        }
        return dateFromCivil(year: year, month: month, day: day,
                             hour: hour, minute: minute, second: second,
                             offsetSeconds: offsetSeconds)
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
        if result.contains("{start}") {
            result = result.replacingOccurrences(
                of: "{start}",
                with: formatDate(program.start, format: "yyyyMMddHHmmss", timeZone: timeZone))
        }
        if result.contains("{end}") {
            result = result.replacingOccurrences(
                of: "{end}",
                with: formatDate(program.end, format: "yyyyMMddHHmmss", timeZone: timeZone))
        }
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
        let open = "{" + marker
        guard template.contains(open) else { return template }
        var out = String()
        out.reserveCapacity(template.count)
        var cursor = template.startIndex
        while let start = template.range(of: open, range: cursor..<template.endIndex),
              let close = template[start.upperBound..<template.endIndex].firstIndex(of: "}") {
            out.append(contentsOf: template[cursor..<start.lowerBound])
            let format = String(template[start.upperBound..<close])
            out.append(formatDate(date, format: format, timeZone: timeZone))
            cursor = template.index(after: close)
        }
        out.append(contentsOf: template[cursor..<template.endIndex])
        return out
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
