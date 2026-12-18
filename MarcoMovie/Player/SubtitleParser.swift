import Foundation

/// 一条字幕（秒）。
struct SubtitleCue: Equatable {
    var start: Double
    var end: Double
    var text: String
}

/// 外挂字幕解析：SRT / WebVTT / ASS-SSA。纯函数，可单测。
/// 编码：UTF-8 优先，失败回退 GB18030（中文站常见）与 Latin1。
enum SubtitleParser {

    static func parse(data: Data, fileName: String = "") -> [SubtitleCue] {
        let text = decode(data)
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "ass", "ssa":
            return parseASS(text)
        case "vtt":
            return parseSRTLike(text, vtt: true)
        case "srt":
            return parseSRTLike(text, vtt: false)
        default:
            // 按内容嗅探
            if text.contains("[Events]") || text.contains("Dialogue:") {
                return parseASS(text)
            }
            if text.hasPrefix("WEBVTT") {
                return parseSRTLike(text, vtt: true)
            }
            return parseSRTLike(text, vtt: false)
        }
    }

    static func decode(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    // MARK: - SRT / VTT

    static func parseSRTLike(_ raw: String, vtt: Bool) -> [SubtitleCue] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        // 以空行分块
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIndex].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1].trimmingCharacters(in: .whitespaces)
                      .components(separatedBy: " ").first ?? parts[1])
            else { continue }
            let bodyLines = Array(lines[(timeIndex + 1)...])
            guard !bodyLines.isEmpty else { continue }
            let body = stripTags(bodyLines.joined(separator: "\n"))
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// "00:01:02,500" / "01:02.500" / "00:01:02.500" → 秒
    static func parseTimestamp(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":").map(String.init)
        switch parts.count {
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]),
                  let sec = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + sec
        case 2:
            guard let m = Double(parts[0]), let sec = Double(parts[1]) else { return nil }
            return m * 60 + sec
        default:
            return Double(s)
        }
    }

    // MARK: - ASS / SSA

    static func parseASS(_ raw: String) -> [SubtitleCue] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        // Format 行决定字段顺序，缺省按标准 ASS 顺序
        var format: [String] = ["layer", "start", "end", "style", "name",
                                 "marginl", "marginr", "marginv", "effect", "text"]
        var inEvents = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inEvents = trimmed.lowercased() == "[events]"
                continue
            }
            guard inEvents else { continue }
            if trimmed.lowercased().hasPrefix("format:") {
                format = trimmed.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                continue
            }
            guard trimmed.lowercased().hasPrefix("dialogue:") else { continue }
            let payload = String(trimmed.dropFirst("dialogue:".count))
            // Text 字段可含逗号：只切前 (format.count - 1) 个逗号
            let fields = splitASSFields(payload, count: format.count)
            guard fields.count == format.count,
                  let startIdx = format.firstIndex(of: "start"),
                  let endIdx = format.firstIndex(of: "end"),
                  let textIdx = format.firstIndex(of: "text"),
                  let start = parseTimestamp(fields[startIdx]),
                  let end = parseTimestamp(fields[endIdx])
            else { continue }
            let body = cleanASSText(fields[textIdx])
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func splitASSFields(_ payload: String, count: Int) -> [String] {
        var fields: [String] = []
        var rest = Substring(payload)
        while fields.count < count - 1, let comma = rest.firstIndex(of: ",") {
            fields.append(String(rest[..<comma]).trimmingCharacters(in: .whitespaces))
            rest = rest[rest.index(after: comma)...]
        }
        fields.append(String(rest).trimmingCharacters(in: .whitespaces))
        return fields
    }

    /// 去 ASS 特效标签 {\...}，\N/\n 换行，\h 空格。
    static func cleanASSText(_ raw: String) -> String {
        var s = raw
        while let open = s.range(of: "{\\"),
              let close = s.range(of: "}", range: open.lowerBound..<s.endIndex) {
            s.removeSubrange(open.lowerBound..<close.upperBound)
        }
        s = s.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        return stripTags(s).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 去 HTML 标签（<i>、<font ...>、VTT 的 <c.xxx> 与时间戳标签）。
    static func stripTags(_ raw: String) -> String {
        var s = raw
        while let open = s.firstIndex(of: "<"),
              let close = s[open...].firstIndex(of: ">") {
            s.removeSubrange(open...close)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 二分查找当前时间应显示的字幕（cues 已按 start 排序）。
    static func cue(at time: Double, in cues: [SubtitleCue]) -> SubtitleCue? {
        var lo = 0, hi = cues.count - 1, candidate: SubtitleCue?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= time {
                candidate = cues[mid]
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard let candidate = candidate, time <= candidate.end else { return nil }
        return candidate
    }
}
